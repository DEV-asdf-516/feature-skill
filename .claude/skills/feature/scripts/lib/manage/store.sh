#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/manage/store.sh — 버전 저장소($STORE_HOME)의 상태: 소스 기록·잠금·스테이징·활성 전환·되돌리기·조회, 사용자 단위 진입 문서
# scripts/feature-skill.sh 만 source 한다(lib/paths.sh·runtime-artifact.sh·release.sh 뒤에). 정의와 상수뿐이다.
#   versions/<id>/      완성·검증된 버전만 있다(스테이징에서 rename 한 번으로 들어온다). 들어온 뒤에는 쓰지 않는다
#   current, previous   versions/<id> 를 가리키는 상대 링크 — 준비한 링크의 rename 으로만 바꾼다(읽는 쪽은 잠그지 않고, 링크가 없는 순간을 보지 않는다)
#   source.json         소스 저장소의 경로(update --source 나 install.sh 의 source-default 가 적는다)
#   staging/<id>/       설치 중인 버전. 읽는 쪽은 무시하고, 다음 update 가 소유 프로세스가 사라진 것만 지운다.
#                       경로에 버전 id 만 넣는다 — 빌드 위치가 바이너리에 남을 수 있어 같은 커밋은 항상 같은 경로에서 빌드한다
#   lock/               update·rollback 의 잠금(소유 pid 와 시작 시각)
# 실패는 [FAIL] + exit 1 이다. 잠금과 이 실행의 스테이징은 EXIT 에서 정리한다.
# =============================================================
STORE_ENTRY_MARKER='<!-- managed-by: feature-skill entry'   # 이 문구로 시작하는 줄이 있는 진입 문서만 update 가 다시 쓴다
STORE_ENTRY_PLACEHOLDER='__FEATURE_SKILL_STORE__'
STORE_LOCKED=""
STORE_STAGE=""
STORE_STAGED=""   # versions/ 옆에서 조립하는 버전의 경로(".<버전 id>.stage") — 같은 부모 안의 이름 바꾸기만으로 들어오게 한다

store_fail() { echo "[FAIL] $*" >&2; exit 1; }

store_home() { # → stdout: 저장소 루트. 환경이 정하지 않았으면 설치된 버전은 자기가 든 저장소를 쓴다
  local home versions="${FEATURE_SKILL_DIR%/*}"
  if [ -z "${FEATURE_SKILL_HOME:-}" ] && [ "$FEATURE_LAYOUT" = shared ] && [ "${versions##*/}" = versions ]; then home="${versions%/*}"; else home="$(release_home)"; fi
  case "$home" in /*) ;; *) home="$PWD/$home" ;; esac
  printf '%s\n' "$home"
}

_store_short() { printf '%s\n' "${1:0:12}"; } # version-id → stdout: 명령이 접두사로 받는 짧은 표기

_store_step() { # name — 테스트 전용 seam: 그 단계가 끝난 지점(FEATURE_SKILL_DEBUG_AT)에서 FEATURE_SKILL_DEBUG_HOOK 을 실행한다
  [ -n "${FEATURE_SKILL_DEBUG_HOOK:-}" ] && [ "${FEATURE_SKILL_DEBUG_AT:-}" = "$1" ] || return 0
  (eval "$FEATURE_SKILL_DEBUG_HOOK")
}

# ---------- 잠금 ----------
_store_process_start() { TZ=UTC LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; } # pid → stdout: 시작 시각(없는 프로세스면 빈 값)

_store_owner_gone() { # owner-file — 기록된 프로세스가 없거나 시작 시각이 다르면 0. 기록이 없거나 불완전하면 1(빼앗지 않는다)
  local pid="" start=""
  { read -r pid; read -r start; } 2>/dev/null < "$1"
  [ -n "$pid" ] && [ -n "$start" ] && [ "$(_store_process_start "$pid")" != "$start" ]
}

_store_lock_own() { # 잠금 디렉터리에 이 프로세스를 적는다
  local start
  start="$(_store_process_start "$$")" && [ -n "$start" ] && printf '%s\n%s\n' "$$" "$start" > "$STORE_HOME/lock/owner.$$" \
    && mv -f "$STORE_HOME/lock/owner.$$" "$STORE_HOME/lock/owner"
}

_store_lock_takeover() { # 소유자가 사라진 잠금을 넘겨받으면 0. 여럿이 동시에 시도해도 takeover 를 만든 하나만, 그 안에서 다시 확인한 뒤 바꾼다
  local dir="$STORE_HOME/lock" rc=1
  _store_owner_gone "$dir/owner" && mkdir "$dir/takeover" 2>/dev/null || return 1
  ! _store_owner_gone "$dir/owner" || { _store_lock_own && rc=0; }
  rmdir "$dir/takeover" 2>/dev/null
  return "$rc"
}

store_lock() { # 저장소의 유일한 쓰기 잠금. FEATURE_SKILL_LOCK_WAIT_SEC(기본 60)초 안에 얻지 못하면 아무것도 바꾸지 않고 exit 1
  local dir="$STORE_HOME/lock" wait_sec="${FEATURE_SKILL_LOCK_WAIT_SEC:-60}" deadline
  [[ "$wait_sec" =~ ^[0-9]+$ ]] || store_fail "FEATURE_SKILL_LOCK_WAIT_SEC 는 0 이상의 정수(초)여야 한다: '$wait_sec'"
  deadline=$((SECONDS + 10#$wait_sec))
  trap _store_cleanup EXIT
  trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
  while :; do
    if mkdir "$dir" 2>/dev/null; then
      STORE_LOCKED=1
      _store_lock_own || store_fail "잠금에 소유자를 적지 못했다: $dir"
      return 0
    fi
    if _store_lock_takeover; then STORE_LOCKED=1; return 0; fi
    [ "$SECONDS" -lt "$deadline" ] \
      || store_fail "다른 update/rollback 이 저장소를 쓰는 중이다(pid $(sed -n 1p "$dir/owner" 2>/dev/null || true), ${wait_sec}초 기다림) — 아무것도 바꾸지 않았다. 끝난 뒤 다시 실행한다. 그런 프로세스가 없으면 $dir 을 지운다"
    sleep 0.2
  done
}

_store_cleanup() { # EXIT — 이 실행의 스테이징과 잠금. 잠금은 rename 으로 먼저 치운다(지우다 끝나도 소유자 없는 잠금이 남지 않는다)
  [ -z "$STORE_STAGE" ] || _store_remove_tree "$STORE_STAGE"
  [ -z "$STORE_STAGED" ] || _store_remove_staged "$STORE_STAGED"
  [ -n "$STORE_LOCKED" ] || return 0
  mv "$STORE_HOME/lock" "$STORE_HOME/.lock-released.$$" && rm -rf "$STORE_HOME/.lock-released.$$"
  STORE_LOCKED=""
}

_store_remove_tree() { # dir — 조립된 버전의 디렉터리는 읽기 전용이다
  [ -d "$1" ] || return 0
  find "$1" -type d ! -perm -u+w -exec chmod u+w {} +
  rm -rf "$1"
}

_store_remove_staged() { # path — 조립 중이던 버전 디렉터리와 그 옆의 배포 파일 목록
  _store_remove_tree "$1"
  rm -f "$1.shipped-files.tsv"
}

_store_sweep() { # 끝나지 못한 이전 실행이 남긴 것. 잠근 상태에서 부른다
  local dir
  rm -rf "$STORE_HOME"/.lock-released.*
  for dir in "$STORE_HOME"/versions/.*.stage; do   # 잠근 상태이므로 끝나지 못한 이전 update 의 것이다
    [ ! -e "$dir" ] || _store_remove_staged "$dir"
  done
  for dir in "$STORE_HOME"/staging/*/; do
    [ -d "$dir" ] || continue
    [ -f "$dir/owner" ] && ! _store_owner_gone "$dir/owner" || _store_remove_tree "${dir%/}"
  done
}

# ---------- 파일·링크 ----------
_store_write() { # dest mode — stdin 의 내용이 dest 와 다를 때만 rename 으로 바꾼다. 바꿨으면 STORE_WROTE=1
  local tmp="$1.tmp.$$"
  STORE_WROTE=""
  cat > "$tmp" && chmod "$2" "$tmp" || return 1
  if [ -f "$1" ] && [ ! -L "$1" ] && cmp -s "$tmp" "$1"; then rm -f "$tmp"; return; fi
  mv -f "$tmp" "$1" && STORE_WROTE=1
}

_store_link() { # name target — 준비한 링크를 rename 으로 바꿔 넣는다. 기존 링크를 따라가지 않는 mv 옵션(BSD -h, GNU -T)은 준비 단계의 rename 으로 한 번 정한다
  local new="$STORE_HOME/.$1.new"
  rm -f "$new" "$new.ready" && ln -s "$2" "$new" || return 1
  if [ -z "${STORE_MV_OPTION:-}" ]; then
    if mv -f -h "$new" "$new.ready" 2>/dev/null; then STORE_MV_OPTION=-h; else STORE_MV_OPTION=-T; fi
  fi
  [ -L "$new.ready" ] || mv -f "$STORE_MV_OPTION" "$new" "$new.ready" || return 1
  mv -f "$STORE_MV_OPTION" "$new.ready" "$STORE_HOME/$1"
}

_store_linked() { # current|previous → stdout: 가리키는 버전 id(링크가 없으면 빈 값)
  local target
  target="$(readlink "$STORE_HOME/$1" 2>/dev/null)" || return 0
  printf '%s\n' "${target##*/}"
}

store_current() { # → stdout: 기본 버전의 물리 디렉터리. 링크는 한 번만 읽는다. 없으면 1
  local target
  target="$(readlink "$STORE_HOME/current" 2>/dev/null)" && (cd "$STORE_HOME/$target" 2>/dev/null && pwd -P)
}

_store_source() { jq -r '.source // empty' "$STORE_HOME/source.json" 2>/dev/null; } # → stdout: 기록된 소스 저장소(없으면 빈 값)

_store_activate() { # version-id — 검증된 설치 버전을 기본으로. previous 를 먼저 바꾸고 current 를 마지막에 바꾼다 — current 의 rename 이 전환의 커밋 지점이라 그 뒤에는 previous 도 맞다
  local former; former="$(_store_linked current)"
  if [ "$former" = "$1" ]; then echo "[OK] 이미 기본 버전이다: $(_store_short "$1")"; return 0; fi
  [ -z "$former" ] || _store_link previous "versions/$former" || store_fail "직전 버전을 적지 못했다: $STORE_HOME/previous — 기본 버전은 그대로다"
  _store_step previous
  _store_link current "versions/$1" || store_fail "기본 버전을 전환하지 못했다: $STORE_HOME/current"
  _store_step switch
  echo "[OK] 기본 버전: $(_store_short "$1")${former:+ (직전: $(_store_short "$former"))} — 이후 새로 시작하는 피처에만 적용된다"
}

_store_restore_default() { # former former-previous — 전환 뒤의 단계가 실패했을 때 기본 버전을 전환 전으로 되돌린다
  if [ -n "$1" ]; then
    _store_link current "versions/$1"
    if [ -n "$2" ]; then _store_link previous "versions/$2"; else rm -f "$STORE_HOME/previous"; fi
  else rm -f "$STORE_HOME/current" "$STORE_HOME/previous"; fi
}

_store_open() { # 저장소를 만들고(없으면) 잠근다 → STORE_HOME 은 물리 경로
  mkdir -p "$STORE_HOME" 2>/dev/null && [ -w "$STORE_HOME" ] || store_fail "저장소 디렉터리를 만들거나 쓸 수 없다: $STORE_HOME"
  STORE_HOME="$(cd "$STORE_HOME" && pwd -P)"
  store_lock
}

_store_record_source() { jq -n --arg s "$1" '{source: $s}' | _store_write "$STORE_HOME/source.json" 644; } # source-repo

store_source_default() { # checkout — 소스 저장소 기록이 없을 때만 이 체크아웃을 적는다(install.sh 의 첫 단계)
  local source recorded
  [ "$#" = 1 ] || store_fail "source-default <소스 체크아웃>"
  source="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" && [ -n "$source" ] || store_fail "소스 체크아웃이 git working tree 가 아니다: $1 — git clone 으로 받은 저장소에서 실행한다"
  _store_open
  recorded="$(_store_source)"
  if [ -n "$recorded" ]; then echo "[OK] 기록된 소스 저장소를 쓴다: $recorded"; return 0; fi
  _store_record_source "$source" || store_fail "소스 저장소를 적지 못했다: $STORE_HOME/source.json"
  echo "[OK] 소스 저장소를 기록했다: $source"
}

# ---------- update ----------
_store_self_check() { # version-dir project-dir — 임시 프로젝트에서 그 버전의 경로·설정 로드까지 실행한다(모델 없음)
  mkdir -p "$2/.claude/feature" "$2/.claude/hooks" \
    && sed 's/"CHANGE_ME"/"true"/' "$1/templates/project/config.sh" > "$2/.claude/feature/config.sh" \
    && cat "$1/templates/project/core_rules.md" > "$2/.claude/hooks/core_rules.md" || return 1
  # 호출한 셸의 설정·경로 변수가 결과를 바꾸지 않게 환경을 비운다
  (cd "$2" && env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" bash -c \
    'git init -q -b main && source "$1/scripts/lib/bootstrap.sh" && [ "$FEATURE_LAYOUT" = shared ] && [ "$FEATURE_SKILL_DIR" -ef "$1" ]' _ "$1") >&2
}

_store_artifact() { # tree function args… — 내보낸 트리의 runtime-artifact.sh 함수 하나를 별도 bash 에서 실행한다. 실패하면 1 과 stdout 의 사유
  env -u BASH_ENV -u ENV bash -c 'source "$1/.claude/skills/feature/scripts/lib/runtime-artifact.sh" || { echo "modules: cannot load the artifact module of the commit"; exit 1; }
    shift; "$@" || { printf "%s\n" "$RUNTIME_ARTIFACT_DETAIL"; exit 1; }' _ "$@" < /dev/null
}

_store_build() { # source commit version-id runtime-dir — 커밋을 스테이징에서 완성해 versions/ 에 넣는다
  local source="$1" commit="$2" version="$3" runtime_dir="$4" stage="$STORE_HOME/staging/$3" installed="$STORE_HOME/versions/$3"
  local tree="$stage/tree" bin="$stage/bin" staged="$STORE_HOME/versions/.$3.stage" kept="기본 버전과 설치된 버전은 그대로다" detail
  [ ! -e "$stage" ] || store_fail "export: 스테이징을 비우지 못했다(다른 프로세스가 쓰는 중일 수 있다): $stage — $kept"
  STORE_STAGE="$stage"
  mkdir -p "$STORE_HOME/versions" "$stage" && STORE_STAGED="$staged" && cp "$STORE_HOME/lock/owner" "$stage/owner" && mkdir "$tree" || store_fail "export: 스테이징을 만들지 못했다: $stage — $kept"
  git -C "$source" archive --format=tar "$commit" | tar -xf - -C "$tree" || store_fail "export: $source 의 커밋 $commit 을 내보내지 못했다 — $kept"
  [ -f "$tree/.claude/skills/feature/scripts/feature-skill.sh" ] \
    || store_fail "RUNTIME_REF_UNSUPPORTED: 커밋 $commit 은 공용 배치를 지원하지 않는다(scripts/feature-skill.sh 없음) — 이후의 커밋을 지정한다. $kept"
  _store_step export

  # 실행 파일의 목록·ABI·세대와 runtime-manifest.json 은 그 커밋의 것이다 — 스테이징과 검증은 내보낸 트리의 모듈이 한다
  if [ -n "$runtime_dir" ]; then
    detail="$(_store_artifact "$tree" runtime_artifact_copy "$runtime_dir" "$bin")" || store_fail "build: $detail — --runtime-dir 에 런타임 실행 파일들과 runtime-manifest.json 이 있어야 한다. $kept"
  else
    command -v cargo >/dev/null 2>&1 \
      || store_fail "build: cargo 없음 — Rust toolchain(rustup)을 설치하고 PATH 에 cargo 를 두거나(예: . \"\$HOME/.cargo/env\") 빌드된 런타임을 --runtime-dir 로 준다. $kept"
    (cd "$tree/rust" && CARGO_TARGET_DIR="$tree/rust/target" cargo build --locked --release) >&2 || store_fail "build: cargo build --locked --release 실패(위 출력 참고) — $kept"
    detail="$(_store_artifact "$tree" runtime_artifact_stage_build "$tree/rust" "$bin")" || store_fail "build: $detail — $kept"
  fi
  detail="$(_store_artifact "$tree" runtime_artifact_verify "$bin")" || store_fail "build: RUNTIME_ARTIFACT_INVALID: $detail — $kept"
  _store_step build

  # 조립은 내보낸 트리의 코드가 한다 — 이 버전이 모르는 항목이 그 커밋에 있을 수 있다. 결과는 이 버전의 release_verify 가 본다
  bash "$tree/.claude/skills/feature/scripts/feature-skill.sh" build-release --tree "$tree" --source-repo "$source" --commit "$commit" --bin "$bin" --dest "$staged" \
    || store_fail "assemble: 커밋 $commit 의 버전 조립 실패(위 출력 참고) — $kept"
  _store_step assemble
  release_verify "$staged" "${staged##*/}" || store_fail "verify: RUNTIME_VERSION_INVALID: $RELEASE_DETAIL — $kept"
  _store_step verify
  _store_self_check "$staged" "$stage/project" || store_fail "self-check: 새 버전이 경로·설정을 읽지 못했다(위 출력 참고) — $kept"
  _store_step self-check

  # 같은 부모 안의 이름 바꾸기라 디렉터리 자신의 쓰기 권한이 필요 없다 — 조립된 읽기 전용 그대로 들어오므로 들어온 순간 완전하다
  mv "$staged" "$installed" || store_fail "rename: versions/ 로 옮기지 못했다: $installed — $kept"
  rm -f "$staged.shipped-files.tsv"; STORE_STAGED=""
  _store_step rename
  release_verify "$installed" || store_fail "verify-installed: RUNTIME_VERSION_INVALID: $RELEASE_DETAIL ($installed) — 기본 버전은 그대로다"
  _store_step verify-installed
  echo "[OK] 설치: $installed"
}

store_update() { # [--source <path>] [--runtime-dir <dir>] [--replace-entry] [ref]
  local given="" source runtime_dir="" replace="" ref="" commit version installed former former_previous
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source) [ "$#" -ge 2 ] && [ -d "$2" ] || store_fail "--source 뒤에 소스 저장소 디렉터리가 필요하다: ${2:-}"; given="$2"; shift ;;
      --runtime-dir) [ "$#" -ge 2 ] && [ -d "$2" ] && runtime_dir="$(cd "$2" && pwd)" || store_fail "--runtime-dir 뒤에 런타임 디렉터리가 필요하다: ${2:-}"; shift ;;
      --replace-entry) replace=1 ;;
      -*) store_fail "알 수 없는 옵션: $1 (update [--source <path>] [--runtime-dir <dir>] [--replace-entry] [ref])" ;;
      *) [ -z "$ref" ] && [ -n "$1" ] || store_fail "ref 는 하나만 받는다"; ref="$1" ;;
    esac
    shift
  done
  ref="${ref:-main}"
  given="${given:-$(_store_source)}"
  [ -n "$given" ] || store_fail "소스 저장소 기록이 없다($STORE_HOME/source.json) — --source <feature-skill 소스 저장소> 로 지정한다"
  source="$(git -C "$given" rev-parse --show-toplevel 2>/dev/null)" && [ -n "$source" ] || store_fail "소스 저장소가 git working tree 가 아니다: $given"
  commit="$(git -C "$source" rev-parse --verify --quiet "$ref^{commit}")" || store_fail "ref '$ref' 을 $source 에서 커밋으로 확정하지 못했다"
  version="$(release_version_id "$commit")" || store_fail "ref '$ref' 을 버전으로 만들 수 없다: $commit"

  _store_open
  _store_step lock
  _store_sweep
  installed="$STORE_HOME/versions/$version"
  if [ -e "$installed" ] || [ -L "$installed" ]; then
    release_verify "$installed" \
      || store_fail "RUNTIME_VERSION_INVALID: $RELEASE_DETAIL — 설치된 버전이 손상됐고 덮어쓰지 않는다. 먼저 옮긴 뒤(mv '$installed' '$installed.damaged') 소스 저장소의 명령으로 다시 설치한다: FEATURE_SKILL_HOME='$STORE_HOME' bash '$source/.claude/skills/feature/scripts/feature-skill.sh' update $commit"
    echo "[OK] 이미 설치된 버전이다(빌드하지 않음): $installed"
  else
    _store_build "$source" "$commit" "$version" "$runtime_dir"
  fi

  # 예측할 수 있는 진입 항목의 실패는 전환 전에 걸러내고, 전환 뒤 단계가 실패하면 기본 버전을 전환 전으로 되돌린다 — 실패한 update 는 기본 버전을 옮겨 놓지 않는다.
  # 전환(current 의 rename)이 커밋 지점이다: 그 뒤에 강제 종료되면 검증을 마친 새 버전이 기본으로 남고, 못 쓴 소스 기록·시작점·진입 문서는 다음 update 가 채운다
  former="$(_store_linked current)"; former_previous="$(_store_linked previous)"
  store_entries_plan "$replace"
  _store_activate "$version"
  _store_update_finish "$installed" || { _store_restore_default "$former" "$former_previous"; store_fail "기본 버전을 전환 전($(_store_short "${former:-없음}"))으로 되돌렸다"; }
  _store_step entries
}

_store_update_finish() { # version-dir — 전환 뒤의 단계: 소스 기록·시작점·진입 문서. 실패하면 1(사유는 stderr)
  _store_record_source "$source" || { echo "[FAIL] 소스 저장소를 적지 못했다: $STORE_HOME/source.json" >&2; return 1; }
  mkdir -p "$STORE_HOME/bin" && _store_write "$STORE_HOME/bin/feature-skill" 755 < "$1/templates/launcher.sh" \
    || { echo "[FAIL] 시작점을 설치하지 못했다: $STORE_HOME/bin/feature-skill" >&2; return 1; }
  store_entries_refresh "$1"
}

# ---------- 사용자 단위 진입 문서 ----------
_store_entry_install() { # template entry-dir — 있으면 문서만 다를 때 바꾸고, 없으면 문서까지 든 디렉터리를 rename 으로 넣는다
  local text staged="${2%/*/*}/.feature-skill-entry.$$" rc=0
  text="$(jq -Rrs --arg from "$STORE_ENTRY_PLACEHOLDER" --arg to "$STORE_HOME" 'split($from) | join($to)' "$1")" && [ -n "$text" ] || return 1
  if [ -d "$2" ]; then _store_write "$2/SKILL.md" 644 <<< "$text"; return; fi
  mkdir -p "${2%/*}" "$staged" && _store_write "$staged/SKILL.md" 644 <<< "$text" && mv "$staged" "$2" || rc=1
  rm -rf "$staged"
  return "$rc"
}

STORE_ENTRY_MOVES=(); STORE_ENTRY_INSTALLS=(); STORE_ENTRY_BACKUP=""
store_entries_plan() { # replace — 진입 항목마다 할 일을 정하고, 쓰기 전에 필요한 디렉터리를 모두 만든다(전환 전). 항목이나 링크는 건드리지 않는다
  local replace="${1:-}" config="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" name entry
  STORE_ENTRY_MOVES=(); STORE_ENTRY_INSTALLS=(); STORE_ENTRY_BACKUP=""
  for name in feature feature-patch; do
    entry="$config/skills/$name"
    # 링크는 대상에 표식이 있어도 관리 항목이 아니다 — 링크를 지나 쓰면 다른 곳의 파일이 바뀐다
    if [ -L "$entry" ] || { [ -e "$entry" ] && { [ -L "$entry/SKILL.md" ] || ! grep -qs "^$STORE_ENTRY_MARKER" "$entry/SKILL.md"; }; }; then
      if [ -z "$replace" ]; then
        echo "[WARN] /$name 은 아직 공용 런타임을 쓰지 않는다 — feature-skill 이 만들지 않은 항목이라 그대로 두었다: $entry$([ ! -L "$entry" ] || printf ' -> %s' "$(readlink "$entry")")"
        echo "       feature-skill update --replace-entry 가 이 항목을 $config/feature-skill-backup/ 아래로 옮기고 공용 진입 문서를 설치한다"
        continue
      fi
      STORE_ENTRY_MOVES+=("$name")
    fi
    STORE_ENTRY_INSTALLS+=("$name")
  done
  if [ "${#STORE_ENTRY_MOVES[@]}" -gt 0 ]; then
    STORE_ENTRY_BACKUP="$config/feature-skill-backup/$(date +%Y%m%d-%H%M%S)-$$"
    mkdir -p "$STORE_ENTRY_BACKUP" || store_fail "기존 진입 항목을 옮길 디렉터리를 만들지 못했다: $STORE_ENTRY_BACKUP — 아무것도 바꾸지 않았고 기본 버전도 그대로다"
  fi
  [ "${#STORE_ENTRY_INSTALLS[@]}" -eq 0 ] || mkdir -p "$config/skills" || store_fail "진입 문서 디렉터리를 만들지 못했다: $config/skills — 아무것도 바꾸지 않았고 기본 버전도 그대로다"
}

store_entries_refresh() { # version-dir — store_entries_plan 이 정한 대로 ${CLAUDE_CONFIG_DIR:-~/.claude}/skills 의 feature·feature-patch 와 ~/.local/bin 의 명령 링크를 쓴다. 실패하면 1(사유는 stderr)
  local config="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" link="$HOME/.local/bin/feature-skill" name
  for name in ${STORE_ENTRY_MOVES[@]+"${STORE_ENTRY_MOVES[@]}"}; do
    mv "$config/skills/$name" "$STORE_ENTRY_BACKUP/$name" || { echo "[FAIL] 기존 진입 항목을 옮기지 못했다: $config/skills/$name" >&2; return 1; }
    echo "[OK] 기존 항목을 옮겼다: $config/skills/$name → $STORE_ENTRY_BACKUP/$name"
  done
  for name in ${STORE_ENTRY_INSTALLS[@]+"${STORE_ENTRY_INSTALLS[@]}"}; do
    _store_entry_install "$1/templates/entry/$name.md" "$config/skills/$name" || { echo "[FAIL] 진입 문서를 쓰지 못했다: $config/skills/$name" >&2; return 1; }
    [ -z "$STORE_WROTE" ] || echo "[OK] 진입 문서: $config/skills/$name/SKILL.md"
  done
  if [ -d "${link%/*}" ] && [ ! -e "$link" ] && [ ! -L "$link" ]; then
    ln -s "$STORE_HOME/bin/feature-skill" "$link" || { echo "[FAIL] 명령 링크를 만들지 못했다: $link" >&2; return 1; }
    echo "[OK] 명령 링크: $link"
  fi
}

# ---------- rollback ----------
store_rollback() { # [version] — 설치된 버전만 쓴다. 빌드하지 않고 버전·프로젝트를 바꾸지 않는다
  local target
  [ "$#" -le 1 ] || store_fail "rollback [version] 은 버전 하나만 받는다"
  [ -d "$STORE_HOME/versions" ] || store_fail "설치된 버전이 없다: $STORE_HOME"
  STORE_HOME="$(cd "$STORE_HOME" && pwd -P)"
  store_lock
  if [ "$#" = 1 ]; then target="$1"; else
    target="$(_store_linked previous)"
    [ -n "$target" ] || store_fail "직전 기본 버전 기록이 없다 — feature-skill status 에 나온 버전 하나를 지정한다"
  fi
  release_find "$STORE_HOME/versions" "$target" || store_fail "$RELEASE_DETAIL — 아무것도 바꾸지 않았다"
  release_verify "$STORE_HOME/versions/$RELEASE_FOUND" || store_fail "RUNTIME_VERSION_INVALID: $RELEASE_DETAIL — 아무것도 바꾸지 않았다"
  _store_activate "$RELEASE_FOUND"
}

# ---------- status ----------
_store_status_json() { # → stdout: 저장소의 사실(JSON). 쓰지 않고 잠그지 않는다
  local current previous id detail versions='[]' mismatches=()
  current="$(_store_linked current)"; previous="$(_store_linked previous)"
  while IFS= read -r id; do
    detail=""; release_verify "$STORE_HOME/versions/$id" || { detail="$RELEASE_DETAIL"; mismatches+=("RUNTIME_VERSION_INVALID: $id: $detail"); }
    versions="$(jq -c --arg id "$id" --arg d "$detail" '. + [{id: $id, valid: ($d == ""), detail: $d}]' <<< "$versions")" || return 1
  done < <(release_ids "$STORE_HOME/versions")
  if [ -z "$current" ]; then mismatches+=("기본 버전이 없다: $STORE_HOME/current")
  elif [ ! -d "$STORE_HOME/versions/$current" ]; then mismatches+=("기본 버전이 설치돼 있지 않다: $current"); fi
  [ -z "$previous" ] || [ -d "$STORE_HOME/versions/$previous" ] || mismatches+=("직전 버전이 설치돼 있지 않다: $previous")
  jq -n --arg store "$STORE_HOME" --arg source "$(_store_source)" --arg current "$current" --arg previous "$previous" --argjson versions "$versions" \
    '{store: $store, source: $source, default: $current, previous: $previous, versions: $versions, project: null, mismatches: $ARGS.positional}' --args ${mismatches[@]+"${mismatches[@]}"}
}

store_status() { # [--json] → 0 불일치 없음 | 1 오류 | 2 불일치 있음
  local json="" state top project
  case "$#:${1:-}" in 0:) ;; 1:--json) json=1 ;; *) store_fail "status 는 --json 만 받는다" ;; esac
  state="$(_store_status_json)" && [ -n "$state" ] || store_fail "저장소 상태를 읽지 못했다: $STORE_HOME"
  if top="$(_feature_paths_top .)"; then
    project="$(project_status "$top" "$(jq -r '.versions[] | select(.valid) | .id' <<< "$state")")" && [ -n "$project" ] || store_fail "프로젝트 상태를 읽지 못했다: $top"
  else project='{"project": null, "mismatches": []}'; fi
  # bound_by 는 이 저장소에서 보이는 결속뿐이다 — 다른 프로젝트의 피처는 어디에도 모아 적지 않는다
  state="$(jq --argjson p "$project" '.project = $p.project | .mismatches += $p.mismatches
    | ([$p.project.features // [] | .[] | select(.version != "")]) as $features
    | .versions |= map(.id as $id | .bound_by = [$features[] | select(.version == $id) | .feature] | .bound_by |= unique)' <<< "$state")" || store_fail "저장소 상태를 합치지 못했다"
  if [ -n "$json" ]; then printf '%s\n' "$state"; else
    jq -r '
      def short: if . == "" then "없음" else .[0:12] end;
      "저장소: \(.store)", "소스: \(if .source == "" then "기록 없음" else .source end)", "기본 버전: \(.default | short)", "직전 버전: \(.previous | short)",
      "설치된 버전:", (.default as $default | .versions[] | "  \(.id | short)  \(if .valid then "유효" else "무효 — \(.detail)" end)\(if .id == $default then "  (기본)" else "" end)\(if .bound_by == [] then "" else "  결속: \(.bound_by | join(", "))" end)"),
      (.project | if . == null then "프로젝트: git 저장소 밖이다" else
        "프로젝트: \(.path)", "  배치: \({shared: "공용", embedded: "프로젝트 사본", uninitialized: "초기화되지 않음", interrupted: "이관이 중단됨"}[.layout])",
        "  설정: \(if .config_file == "" then "없음" else .config_file end)",
        (.unused_definitions[] | "  쓰지 않는 agent 정의: \(.)"),
        (.features[] | "  \(if .kind == "archive" then "archive" else "피처" end) \(.feature): \(if .version == "" then "결속 없음" else "\(.version | short)\(if .installed then "" else " (설치돼 있지 않음)" end)" end)  \(.path)") end),
      (if .mismatches == [] then "불일치 없음" else "불일치:", (.mismatches[] | "  \(.)") end)' <<< "$state"
  fi
  jq -e '.mismatches == []' <<< "$state" >/dev/null || return 2
}
