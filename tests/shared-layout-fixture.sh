#!/usr/bin/env bash
# =============================================================
# 스모크가 source 하는 공용 배치 픽스처 — 작업 트리로 버전 디렉터리를 조립하고 그 버전을 쓰는 임시 프로젝트를 만든다. 모델 호출 0회, 빌드 없음.
# tests/runtime-fixture.sh 를 먼저 source 한다(바이너리는 그 FEATURE_SMOKE_RUNTIME_DIR 이다). 조립·검증은 운영 함수(scripts/lib/release.sh)가 한다.
#   shared_layout_source <dest>                       작업 트리의 런타임 소스(추적 + 무시되지 않은 새 파일) 사본 — 버전마다 다른 내용을 만들 때 이 사본을 고친다
#   shared_layout_generation <source> <runtime-dir>   그 소스의 런타임 기능 세대를 하나 올리고, 그 세대로 답하는 실행 파일(일은 원래 실행 파일에 넘긴다)과 runtime-manifest.json 을 만든다
#   shared_layout_version <store> [commit] [source]   <store>/versions/<id> 를 조립하고 그 경로를 stdout 에 낸다
#   shared_layout_project <dir> <version-dir>         git 저장소 + .claude/feature/config.sh(버전의 템플릿에 명령·backend 를 채운 것) + 위임 훅·프로젝트 소유 훅·설정. 커밋까지 한다
#   shared_layout_initialized <dir> [NAME=value...]   운영 명령으로 만든 프로젝트: git 저장소를 만들고 $FEATURE_SKILL_HOME 의 feature-skill init 을 실행한 뒤 설정 줄을 채우고 커밋한다
#   shared_layout_delegators <dir> <version-dir>      그 버전의 위임 파일을 등록된 훅 경로 여섯 곳에 둔다(shared_layout_project 가 부른다)
#   shared_layout_feature <project> <id> <version-dir>  그 버전의 러너로 피처를 처음 시작해(DESIGN_MISSING 에서 멈춘다) 결속된 worktree 의 경로를 stdout 에 낸다
#   shared_layout_repository <dir> [NAME value...]    임시 소스 저장소(install.sh 와 소스 저장소 표식 포함, Rust 소스는 없다) — 커밋마다 태그: unsupported(관리 명령 없음) → A → B. main 은 A, 체크아웃은 B(브랜치 next)다
#   shared_layout_home <dir>                          HOME·저장소·Claude 설정 위치를 <dir> 아래로 돌린다(export). 관리 명령을 쓰는 스모크는 맨 앞에서 부른다
#   shared_layout_manage <program> [인자...]          관리 명령 실행 — 그 위치들이 임시 디렉터리 아래가 아니면 실행하지 않고 끝낸다
#   shared_layout_codex <file> <state-dir>            가짜 App Server(tests/fake-codex-app-server.py)를 부르는 codex. <state>/<모델>.reply-<n>(없으면 <모델>.reply)이 그 모델의 n 번째 turn 의
#                                                     답이고, <모델>.on-<n> 이 있으면 그 turn 이 시작된 뒤·끝나기 전에 실행한다. 호출은 rpc.log, 서버를 띄운 실행 파일은 servers.log 에 남는다
#   shared_layout_hook <file> <hook> <log>            훅을 감싼 실행 파일 — 이벤트마다 로그 한 줄, SIM_AFTER_DISPATCH 가 있으면 PreToolUse 가 끝난 뒤(상태 DISPATCHING) 그 명령을 실행한다
#   shared_layout_remove <dir>...                     읽기 전용 버전이 든 임시 디렉터리를 지운다
# 공용 버전의 live 뷰어는 늘 실행 파일이라 러너가 터미널 창을 열려고 한다 — 여는 명령을 실패하는 함수로 가린다(SHARED_LAYOUT_VIEWER_LOG 가 있으면 인자를 적는다).
# =============================================================
_shared_layout_viewer() { [ -z "${SHARED_LAYOUT_VIEWER_LOG:-}" ] || printf '%s\n' "$*" >> "$SHARED_LAYOUT_VIEWER_LOG"; return 1; }
osascript() { _shared_layout_viewer "$@"; }
x-terminal-emulator() { _shared_layout_viewer "$@"; }
gnome-terminal() { _shared_layout_viewer "$@"; }
export -f _shared_layout_viewer osascript x-terminal-emulator gnome-terminal
_shared_layout_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$_shared_layout_root/tests/config-fixture.sh"   # config_fixture_set·config_fixture_reset
SHARED_LAYOUT_COMMIT="1111111111111111111111111111111111111111"
for _shared_layout_lib in paths runtime-artifact release; do source "$_shared_layout_root/.claude/skills/feature/scripts/lib/$_shared_layout_lib.sh"; done

shared_layout_source() { # dest
  mkdir -p "$1" || return 1
  (cd "$_shared_layout_root" && git ls-files -z -co --exclude-standard -- .claude .codex feature-live install.sh \
    | while IFS= read -r -d '' file; do
        [ ! -f "$file" ] || { mkdir -p "$1/$(dirname "$file")" && cp "$file" "$1/$file"; } || exit 1
      done) || return 1
  config_fixture_reset "$1/.claude/skills/feature/config.sh"
}

shared_layout_generation() { # source runtime-dir
  local lib="$1/.claude/skills/feature/scripts/lib/runtime-artifact.sh" next=$((FEATURE_RUNTIME_GENERATION + 1)) name info manifest
  sed "s/^FEATURE_RUNTIME_GENERATION=.*/FEATURE_RUNTIME_GENERATION=$next/" "$lib" > "$lib.next" && mv "$lib.next" "$lib" && grep -qx "FEATURE_RUNTIME_GENERATION=$next" "$lib" && mkdir -p "$2" || return 1
  manifest="$(jq -c --argjson g "$next" '.generation = $g' "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")" || return 1
  for name in $FEATURE_RUNTIME_BINARIES; do
    info="$("$FEATURE_SMOKE_RUNTIME_DIR/$name" --runtime-info < /dev/null | jq -c --argjson g "$next" '.generation = $g')" && [ -n "$info" ] || return 1
    printf '#!/usr/bin/env bash\n[ "$*" != --runtime-info ] || { printf "%%s\\n" %q; exit 0; }\nexec %q "$@"\n' "$info" "$FEATURE_SMOKE_RUNTIME_DIR/$name" > "$2/$name" && chmod 755 "$2/$name" || return 1
    manifest="$(jq -c --arg n "$name" --arg sha "$(_runtime_artifact_sha256 "$2/$name")" --argjson size "$(wc -c < "$2/$name" | tr -d ' ')" '.binaries[$n] = {sha256: $sha, size: $size}' <<< "$manifest")" || return 1
  done
  printf '%s\n' "$manifest" > "$2/runtime-manifest.json"
}

shared_layout_version() { # store [commit] [source]
  local commit="${2:-$SHARED_LAYOUT_COMMIT}" source="${3:-}" version
  version="$1/versions/$(release_version_id "$commit")" || return 1
  if [ -z "$source" ]; then
    source="$1/source-$commit"
    shared_layout_source "$source" || return 1
  fi
  mkdir -p "$1/versions" && : > "$1/shipped-files.tsv" || return 1
  release_assemble "$source" "$FEATURE_SMOKE_RUNTIME_DIR" "$commit" "2026-01-01T00:00:00+00:00" "$1/shipped-files.tsv" "$version" \
    || { echo "[shared-layout-fixture] 버전 조립 실패: $RELEASE_DETAIL" >&2; return 1; }
  printf '%s\n' "$version"
}

SHARED_LAYOUT_DELEGATED=".claude/hooks/feature_native_agent.sh .claude/hooks/feature_native_wake.sh .claude/hooks/feature_continuation_notice.sh .claude/hooks/compact_recovery.sh \
  .claude/skills/feature/scripts/hooks/tool-output.sh .claude/skills/feature/scripts/hooks/precompact.sh"
shared_layout_delegators() { # dir version-dir
  local path
  for path in $SHARED_LAYOUT_DELEGATED; do
    mkdir -p "$1/${path%/*}" && cat "$2/templates/project/delegator.sh" > "$1/$path" && chmod 755 "$1/$path" || return 1
  done
}

shared_layout_project() { # dir version-dir
  local config="$1/.claude/feature/config.sh" template="$2/templates/project" pair
  mkdir -p "$1/.claude/feature" "$1/.claude/hooks" "$1/.codex/hooks" || return 1
  # 버전의 템플릿은 읽기 전용이다 — cp 는 그 권한까지 옮긴다
  cat "$template/config.sh" > "$config" && cat "$template/core_rules.md" > "$1/.claude/hooks/core_rules.md" \
    && cat "$template/settings.json" > "$1/.claude/settings.json" && cat "$template/hooks.json" > "$1/.codex/hooks.json" \
    && cat "$template/worker_guard.sh" > "$1/.codex/hooks/worker_guard.sh" \
    && cat "$template/pre_bash_guard.sh" > "$1/.claude/hooks/pre_bash_guard.sh" && chmod 755 "$1/.claude/hooks/pre_bash_guard.sh" \
    && shared_layout_delegators "$1" "$2" || return 1
  for pair in TEST_CMD=true LINT_CMD=true CLAUDE_BACKEND=legacy_cli CODEX_BACKEND=legacy_exec BASELINE_CHECK=0; do
    config_fixture_set "$config" "${pair%%=*}" "${pair#*=}" || return 1
  done
  printf '.agent-work/\n' > "$1/.gitignore" && echo base > "$1/base.txt" \
    && (cd "$1" && git init -q -b main && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline)
}

shared_layout_initialized() { # dir [NAME=value...]
  local dir="$1" pair; shift
  git init -q -b main "$dir" && (cd "$dir" && shared_layout_manage "$FEATURE_SKILL_HOME/bin/feature-skill" init) || return 1
  for pair in "$@"; do config_fixture_set "$dir/.claude/feature/config.sh" "${pair%%=*}" "${pair#*=}" || return 1; done
  (cd "$dir" && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm init)
}

shared_layout_feature() { # project id version-dir
  local rc=0 tree; tree="$(cd "$1/.." && pwd -P)/$(basename "$1")-feature-$2"
  (cd "$1" && bash "$3/scripts/feature-run.sh" --feature "$2") > "$1/../feature-$2.log" 2>&1 < /dev/null || rc=$?
  [ "$rc" = 3 ] && [ -f "$tree/.agent-work/runtime.json" ] || { echo "[shared-layout-fixture] 피처 $2 시작 실패(rc $rc): $(tail -5 "$1/../feature-$2.log")" >&2; return 1; }
  printf '%s\n' "$tree"
}

shared_layout_repository() { # dir [NAME value...]
  local dir="$1" skill="$1/.claude/skills/feature" held="$1.held"; shift
  shared_layout_source "$dir" || return 1
  # 검사가 요구하는 설정만 이 임시 배포본에 고정한다.
  if [ "$#" -gt 0 ]; then config_fixture_set "$skill/config.sh" "$@" || return 1; fi
  mkdir -p "$dir/rust/crates/feature-contract" "$held" && cp "$_shared_layout_root/rust/Cargo.lock" "$dir/rust/" \
    && cp "$_shared_layout_root/rust/crates/feature-contract/Cargo.toml" "$dir/rust/crates/feature-contract/" \
    && mv "$skill/scripts/feature-skill.sh" "$held/" && cp "$skill/SKILL.md" "$held/SKILL.md" && echo "처음 배포된 본문" >> "$skill/SKILL.md" \
    && git init -q -b main "$dir" && _shared_layout_commit "$dir" unsupported "2026-01-01T00:00:00+00:00" || return 1
  mv "$held/feature-skill.sh" "$skill/scripts/" && mv "$held/SKILL.md" "$skill/SKILL.md" && rmdir "$held" \
    && _shared_layout_commit "$dir" A "2026-01-02T00:00:00+00:00" || return 1
  echo "버전 B 에서 더한 줄" >> "$skill/references/pitfalls.md" \
    && git -C "$dir" checkout -q -b next && _shared_layout_commit "$dir" B "2026-01-03T00:00:00+00:00"
}

_shared_layout_commit() { # repo tag commit-time — 작업 트리 전부를 커밋하고 태그를 단다
  git -C "$1" add -A -f && GIT_COMMITTER_DATE="$3" git -C "$1" -c user.email=smoke@test -c user.name=smoke commit -qm "$2" && git -C "$1" tag "$2"
}

shared_layout_home() { # dir
  mkdir -p "$1/home" || return 1
  export HOME="$1/home" XDG_DATA_HOME="$1/home/.local/share" CLAUDE_CONFIG_DIR="$1/home/.claude" FEATURE_SKILL_HOME="$1/store" FEATURE_CLAUDE_MANAGED_DIR="$1/managed"
}

_shared_layout_temporary() { # path — 존재하는 가장 가까운 상위 디렉터리의 물리 경로가 임시 디렉터리 아래면 0
  local at="$1" root
  while [ -n "$at" ] && [ ! -d "$at" ]; do case "$at" in */*) at="${at%/*}" ;; *) return 1 ;; esac; done
  at="$(cd "${at:-/}" && pwd -P)" || return 1
  for root in "${TMPDIR:-/tmp}" /tmp; do
    root="$(cd "$root" 2>/dev/null && pwd -P)" || continue
    case "$at" in "$root"/*) return 0 ;; esac
  done
  return 1
}

shared_layout_manage() { # program [args...]
  local name
  for name in HOME FEATURE_SKILL_HOME CLAUDE_CONFIG_DIR; do
    _shared_layout_temporary "${!name:-}" \
      || { echo "[shared-layout-fixture] $name('${!name:-}')이 임시 디렉터리 아래가 아니다 — 관리 명령을 실행하지 않는다(shared_layout_home 을 먼저 부른다)" >&2; exit 1; }
  done
  bash "$@"
}

shared_layout_remove() { # dir...
  chmod -R u+w "$@" 2>/dev/null
  rm -rf "$@"
}

shared_layout_codex() { # file state-dir
  mkdir -p "$2" "$(dirname "$1")" || return 1
  { printf '#!/usr/bin/env bash\nstate=%q; fake=%q\n' "$2" "$_shared_layout_root/tests/fake-codex-app-server.py"; cat <<'CODEX'; } > "$1" && chmod +x "$1"
export FAKE_STATE="$state" FAKE_LOG="$state/rpc.log"
case " $* " in
  *" --help "*|*" generate-json-schema "*|*" --print-startup-config "*) exec python3 "$fake" "$@" ;;
  " app-server "*) ;;
  *) exec python3 "$fake" "$@" ;;
esac
model=""
for arg in "$@"; do case "$arg" in model=*) model="${arg#model=}"; model="${model//\"/}" ;; esac; done
n=$(( $(cat "$state/$model.turns" 2>/dev/null || echo 0) + 1 ))
reply="$state/$model.reply-$n"; [ -f "$reply" ] || reply="$state/$model.reply"
[ ! -f "$reply" ] || cat "$reply" > "$state/reply-default.txt"
printf '%s %s\n' "${model:--}" "$(ps -o command= -p "$PPID")" >> "$state/servers.log"
python3 -u "$fake" "$@" | while IFS= read -r line; do
  case "$line" in
    *'"method": "turn/started"'*)
      echo "$n" > "$state/$model.turns"
      [ ! -f "$state/$model.on-$n" ] || bash "$state/$model.on-$n" > "$state/$model.on-$n.log" 2>&1 < /dev/null ;;
  esac
  printf '%s\n' "$line"
done
CODEX
}

shared_layout_hook() { # file hook log
  { printf '#!/usr/bin/env bash\nhook=%q; log=%q\n' "$2" "$3"; cat <<'HOOK'; } > "$1" && chmod +x "$1"
payload="$(cat)"; rc=0
event="$(jq -r '"\(.hook_event_name) \(.tool_name // "-")"' <<< "$payload")"
out="$("$hook" <<< "$payload")" || rc=$?
printf '%s %s\n' "$event" "$(jq -r '.hookSpecificOutput.permissionDecision // "-"' <<< "${out:-null}" 2>/dev/null)" >> "$log"
case "$event" in "PreToolUse "*) [ -z "${SIM_AFTER_DISPATCH:-}" ] || eval "$SIM_AFTER_DISPATCH" >&2 ;; esac
[ -z "$out" ] || printf '%s\n' "$out"
exit "$rc"
HOOK
}
