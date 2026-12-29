#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/paths.sh — 런타임 배치(공용 버전 디렉터리 / 프로젝트 사본)와 경로 확정
# 배치 판정과 경로 다섯(런타임·원본·실행 루트·설정 파일, 그 실행 루트 기준의 WORK_DIR)은 이 파일만 정한다. 다른 모듈은 아래 변수를 읽는다.
# scripts/lib/bootstrap.sh 가 맨 먼저 source 하고, 로더를 읽지 않는 단독 도구는 이 파일만 source 해도 된다(설정·다른 모듈 불필요). 정의만 있다.
#   shared   = 런타임 디렉터리에 release-manifest.json 이 있다. 런타임은 어느 프로젝트에도 속하지 않으므로 프로젝트는 git 과 피처 기록으로만 정한다(전부 물리 경로).
#   embedded = 없다. 프로젝트의 .claude/skills/feature 사본이고 종전 유도(적힌 그대로의 논리 경로)를 쓴다. FEATURE_ORIGIN_ROOT 는 정하지 않는다 — 정의되지 않은 상태가
#              native_origin_root 등의 종전 유도를 고른다.
# shared 의 실패는 PROJECT_PATH_INVALID + exit 1 이다 — 아무것도 쓰기 전이고, 다른 저장소·공용 설치 위치로 넘어가지 않는다.
# =============================================================
feature_runtime_layout() { # runtime-dir → stdout: shared | embedded
  if [ -e "$1/release-manifest.json" ] || [ -L "$1/release-manifest.json" ]; then echo shared; else echo embedded; fi
}

# Render a single argument without splitting UTF-8 bytes in Bash 3.2's %q.
# Keep ordinary paths readable. Control characters use ASCII-only ANSI-C escapes.
feature_shell_word() {
  local LC_ALL=C
  case "$1" in
    *[[:cntrl:]]*) printf '%q' "$1";;
    ''|*[!a-zA-Z0-9_./:@%+=,-]*) jq -nj --arg word "$1" '$word | @sh';;
    *) printf '%s' "$1";;
  esac
}

runtime_repair_hint() { # → stdout: 이 런타임의 파일이 없거나 손상됐을 때 사용자가 할 일(문장 하나)
  local version="${FEATURE_SKILL_DIR##*/}"
  if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then printf '이 버전을 다시 설치한다: feature-skill update %s' "${version%%-*}"
  else printf '이 프로젝트 사본의 피처를 모두 마친 뒤 feature-skill init 을 실행하거나, 사본이 나온 커밋의 install.sh 로 사본을 복원한다'; fi
}

feature_paths_fail() { # reason
  echo "[FAIL] PROJECT_PATH_INVALID: $1" >&2
  exit 1
}

_feature_paths_via_link() { # absolute-path link — 경로를 심볼릭 링크마다 풀어 가다 그 링크(물리 위치)를 지나면 0
  local rest="$1" at="" part target hops=0
  while [ -n "$rest" ]; do
    part="${rest%%/*}"
    case "$rest" in */*) rest="${rest#*/}" ;; *) rest="" ;; esac
    case "$part" in
      ''|.) continue ;;
      ..) at="${at%/*}"; continue ;;
    esac
    if [ ! -L "$at/$part" ]; then at="$at/$part"; continue; fi
    [ "$at/$part" != "$2" ] || return 0
    hops=$((hops + 1)); [ "$hops" -le 40 ] || return 1
    target="$(readlink "$at/$part")" || return 1
    case "$target" in /*) at="" ;; esac
    rest="$target${rest:+/$rest}"
  done
  return 1
}

# 실행 중인 프로그램이 current 를 따라가면 업데이트 도중 두 버전이 섞인다 — 풀리지 않은 current 로 시작한 실행은 거부한다.
feature_paths_runtime() { # runtime-dir → FEATURE_LAYOUT FEATURE_SKILL_DIR
  local physical
  FEATURE_LAYOUT="$(feature_runtime_layout "$1")"
  FEATURE_SKILL_DIR="$1"
  [ "$FEATURE_LAYOUT" = shared ] || return 0
  physical="$(cd "$1" && pwd -P)" || feature_paths_fail "런타임 디렉터리를 열 수 없다: $1"
  ! _feature_paths_via_link "$1" "$(dirname "$(dirname "$physical")")/current" \
    || feature_paths_fail "런타임을 current 링크로 시작했다($1) — 버전 디렉터리의 물리 경로로 시작한다: $physical"
  FEATURE_SKILL_DIR="$physical"
}

_feature_paths_top() { # dir → stdout: 그 디렉터리가 속한 git working tree 루트(물리 경로)
  local top
  top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" && [ -n "$top" ] && (cd "$top" && pwd -P)
}

_feature_paths_explicit_root() { # 변수이름 dir → stdout: 물리 경로. working tree 의 루트가 아니면 사유를 stderr 에 내고 1
  local top
  top="$(_feature_paths_top "$2")" && [ "$top" = "$(cd "$2" && pwd -P)" ] \
    || { echo "$1($2)이 git working tree 의 루트가 아니다" >&2; return 1; }
  printf '%s\n' "$top"
}

_feature_paths_common_dir() { # dir → stdout: git common dir(물리 경로)
  (cd "$1" && common="$(git rev-parse --git-common-dir 2>/dev/null)" && cd "$common" && pwd -P)
}

_feature_paths_recorded() { # record-file key → stdout: 기록된 원본(파일이나 값이 없으면 빈 값). 읽지 못하면 1
  [ -e "$1" ] || return 0
  jq -r --arg k "$2" '.[$k] // ""' "$1" 2>/dev/null
}

feature_paths_establish() { # → FEATURE_LAYOUT FEATURE_SKILL_DIR PROJECT_ROOT FEATURE_CONFIG_FILE, shared 면 FEATURE_ORIGIN_ROOT 도. 실패하면 exit 1
  local execution origin recorded record_file common main
  feature_paths_runtime "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  if [ "$FEATURE_LAYOUT" = embedded ]; then
    PROJECT_ROOT="${FEATURE_PROJECT_ROOT:-$(cd "$FEATURE_SKILL_DIR/../../.." && pwd)}"
    FEATURE_CONFIG_FILE="$FEATURE_SKILL_DIR/config.sh"
    # 스킬의 소스 저장소에서는 그 config.sh 가 배포 템플릿이다 — 저장소 자신의 검사 명령을 거기 적으면 배포본과 스모크 픽스처로 샌다
    origin="$(cd "$FEATURE_SKILL_DIR/../../.." && pwd)" || feature_paths_fail "런타임의 저장소 루트를 열 수 없다: $FEATURE_SKILL_DIR"
    if [ -f "$origin/rust/crates/feature-contract/Cargo.toml" ] && [ -f "$origin/.claude/feature/config.sh" ]; then
      FEATURE_CONFIG_FILE="$origin/.claude/feature/config.sh"
    fi
    return 0
  fi

  if [ -n "${FEATURE_PROJECT_ROOT:-}" ]; then
    execution="$(_feature_paths_explicit_root FEATURE_PROJECT_ROOT "$FEATURE_PROJECT_ROOT" 2>&1)" || feature_paths_fail "$execution"
  else
    execution="$(_feature_paths_top .)" || feature_paths_fail "현재 디렉터리($PWD)가 git working tree 안이 아니다 — 프로젝트(피처 worktree) 안에서 실행하거나 FEATURE_PROJECT_ROOT 로 지정한다"
  fi

  # 설정 파일은 원본이 고르므로 원본을 찾을 때 설정(WORK_DIR 포함)을 읽을 수 없다 — 기록은 고정 위치 .agent-work 에서만 본다
  record_file="$execution/.agent-work/runtime.json"
  recorded="$(_feature_paths_recorded "$record_file" origin_root)" || feature_paths_fail "원본 기록을 읽을 수 없다: $record_file"
  if [ -z "$recorded" ]; then
    record_file="$execution/.agent-work/feature.json"
    recorded="$(_feature_paths_recorded "$record_file" source_root)" || feature_paths_fail "원본 기록을 읽을 수 없다: $record_file"
  fi
  if [ -n "${FEATURE_ORIGIN_ROOT:-}" ]; then
    origin="$(_feature_paths_explicit_root FEATURE_ORIGIN_ROOT "$FEATURE_ORIGIN_ROOT" 2>&1)" || feature_paths_fail "$origin"
  elif [ -n "$recorded" ]; then
    origin="$(_feature_paths_explicit_root "$record_file 의 원본" "$recorded" 2>&1)" || feature_paths_fail "$origin"
  else
    origin="$execution"
  fi

  FEATURE_ORIGIN_ROOT="$origin"
  feature_paths_same_repository "$execution"
  _feature_paths_match_record "$record_file" "$recorded"

  FEATURE_CONFIG_FILE="$origin/.claude/feature/config.sh"
  if [ ! -f "$FEATURE_CONFIG_FILE" ]; then
    common="$(_feature_paths_common_dir "$origin")" && main="$(_feature_paths_top "$common/..")" || main="$origin"
    [ -f "$main/.claude/feature/config.sh" ] \
      || feature_paths_fail "프로젝트 설정이 없다: $FEATURE_CONFIG_FILE — 이 프로젝트에서 feature-skill init 을 먼저 실행한다"
    FEATURE_CONFIG_FILE="$main/.claude/feature/config.sh"
  fi
  PROJECT_ROOT="$execution"
  # 상대 경로로 받은 명시 루트는 이후의 cd 와 자식 프로세스에서 다른 곳을 가리킨다
  [ -z "${FEATURE_PROJECT_ROOT:-}" ] || FEATURE_PROJECT_ROOT="$execution"
}

feature_paths_same_repository() { # working-tree — 확정한 원본과 git common dir 가 같아야 한다
  local common_tree common_origin
  common_tree="$(_feature_paths_common_dir "$1")" && common_origin="$(_feature_paths_common_dir "$FEATURE_ORIGIN_ROOT")" && [ "$common_tree" = "$common_origin" ] \
    || feature_paths_fail "작업 트리($1)와 원본($FEATURE_ORIGIN_ROOT)이 같은 저장소가 아니다(git common dir: ${common_tree:-확인 불가} / ${common_origin:-확인 불가})"
}

_feature_paths_match_record() { # record-file recorded-origin
  [ -n "$2" ] || return 0
  [ "$(cd "$2" 2>/dev/null && pwd -P)" = "$FEATURE_ORIGIN_ROOT" ] \
    || feature_paths_fail "$1 에 기록된 원본($2)이 이 실행의 원본($FEATURE_ORIGIN_ROOT)과 다르다 — 기록된 원본이나 그 피처 worktree 에서 실행한다"
}

feature_paths_check_feature_record() { # working-tree — 설정을 읽은 뒤의 WORK_DIR 에 있는 feature.json 의 source_root 가 확정한 원본이어야 한다
  local file recorded
  case "$WORK_DIR" in /*) file="$WORK_DIR/feature.json" ;; *) file="$1/$WORK_DIR/feature.json" ;; esac
  recorded="$(_feature_paths_recorded "$file" source_root)" || feature_paths_fail "원본 기록을 읽을 수 없다: $file"
  _feature_paths_match_record "$file" "$recorded"
}
