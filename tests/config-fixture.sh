#!/usr/bin/env bash
# =============================================================
# 스모크·회귀 스크립트가 source 하는 설정 픽스처 — 스킬 사본의 config.sh 를 배포 템플릿으로 바꾸고 값을 채운다. 모델 호출 0회, 빌드 없음.
# 작업 트리의 .claude/skills/feature/config.sh 는 사용자 편집 파일이다(TEST_CMD·알림 토픽·명령 치환이 든 값 등). 일반 스모크의 사본에는 그 내용을 한 줄도 남기지 않는다.
# 배포본은 커밋된 파일로만 조립되므로(scripts/lib/release.sh 의 release_assemble) 배포 템플릿은 이 저장소 HEAD 의 그 파일이다.
# 그래서 커밋하지 않은 config.sh 템플릿 변경(새 설정 줄 등)은 일반 스모크의 사본에 없다 — 그 설정이 필요한 스모크는 config_fixture_set 으로 줄을 넣는다.
# 실제 사용자 설정이 필요한 유료 회귀(tests/*-regression.sh)는 reset 대신 작업 트리의 config.sh 를 복사해 쓴다.
#   config_fixture_set <config-file> <NAME> <value> [<NAME> <value>]...
#                                                    이름마다 로더가 읽는 줄 모양(앞 공백·export·같은 이름 여러 줄·줄 없음)을 모두 NAME="value" 로 바꾼 뒤,
#                                                    임시 디렉터리에서 깨끗한 셸로 한 번만 source 해 끝까지 돌고 모든 값이 맞는지 확인한다. 못 맞추면 그 셸을 끝낸다(exit 1)
#   config_fixture_own_dir <copy-root> <dir>...      사본 루트부터 각 dir 까지 심볼릭 링크인 디렉터리가 있으면 그 셸을 끝낸다(exit 1) — 사본을 만든 직후, 사본에 쓰거나 지우기 전에 부른다
#   config_fixture_template                          배포 템플릿(HEAD 의 config.sh)을 stdout 에 낸다. 읽지 못하면 실패한다
#   config_fixture_reset <config-file>               파일을 배포 템플릿으로 통째로 바꾸고(기존 내용은 읽지도 source 하지도 않는다) BASELINE_CHECK="0" 을 넣는다. 못 바꾸면 그 셸을 끝낸다(exit 1).
#                                                    작업 트리에서 스킬을 복사한 픽스처는 복사 직후 이것을 부른다
# =============================================================
_config_fixture_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 같은 디렉터리의 새 일반 파일에 다 쓴 뒤 교체한다. 복사한 설정이 링크여도 링크 대상을 쓰지 않는다.
config_fixture_write() { # config-file producer [args...]
  local file="$1" tmp
  shift
  [ ! -d "$file" ] && tmp="$(mktemp "$file.tmp.XXXXXX")" || return 1
  if "$@" > "$tmp" && [ -s "$tmp" ] && mv -f "$tmp" "$file"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# config_fixture_write 는 파일 자신의 링크만 끊는다 — 사본 루트부터 dir 까지 디렉터리가 심볼릭 링크이면 그 아래에 쓴 파일은 링크 대상(사용자 원본)에 써진다.
# 그런 디렉터리가 있으면 쓰기 전에 그 셸을 끝낸다(exit 1). 링크를 끊거나 옮기지 않는다
config_fixture_own_dir() { # copy-root dir...
  local root="$1" dir rest cur
  [ "$#" -ge 2 ] || { echo "[config-fixture] 사용법: config_fixture_own_dir <copy-root> <dir>..." >&2; exit 1; }
  shift
  [ ! -L "$root" ] || { echo "[config-fixture] 사본 루트 $root 가 심볼릭 링크다 — 쓰지 않고 멈춘다" >&2; exit 1; }
  for dir in "$@"; do
    case "$dir" in "$root"/*) ;; *) echo "[config-fixture] $dir 가 사본 루트 $root 아래가 아님" >&2; exit 1;; esac
    rest="${dir#"$root"/}"; cur="$root"
    while [ -n "$rest" ]; do
      cur="$cur/${rest%%/*}"
      case "$rest" in */*) rest="${rest#*/}";; *) rest="";; esac
      [ ! -L "$cur" ] || { echo "[config-fixture] $cur 가 심볼릭 링크다 — 그 아래에 쓰면 링크 대상이 바뀐다. 쓰지 않고 멈춘다" >&2; exit 1; }
    done
    [ -d "$dir" ] || { echo "[config-fixture] $dir 가 디렉터리가 아님" >&2; exit 1; }
  done
}

config_fixture_set() { # config-file NAME value [NAME value]...
  local file dir verdict pairs
  [ "$#" -ge 3 ] && [ $(( ($# - 1) % 2 )) = 0 ] \
    || { echo "[config-fixture] 사용법: config_fixture_set <config-file> <NAME> <value> [<NAME> <value>]..." >&2; exit 1; }
  file="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")" || { echo "[config-fixture] $1 의 위치를 찾지 못함" >&2; exit 1; }
  shift; pairs=("$@")
  # 모든 이름을 먼저 바꾼다 — 바꾸는 도중의 파일(아직 안 바꾼 값의 명령 치환)을 source 하지 않는다
  while [ "$#" -gt 0 ]; do
    config_fixture_write "$file" awk -v name="$1" -v line="$1=\"$2\"" '{ s = $0; sub(/^[[:space:]]*/, "", s); sub(/^export[[:space:]]+/, "", s) }
      index(s, name "=") == 1 { print line; found = 1; next } { print } END { if (!found) print line }' "$file" \
      || { echo "[config-fixture] $file 의 $1 를 '$2' 로 바꾸지 못함" >&2; exit 1; }
    shift 2
  done
  dir="$(mktemp -d)" || { echo "[config-fixture] 확인용 임시 디렉터리를 만들지 못함" >&2; exit 1; }
  # 설정 파일이 도중에 exit 해도 확인을 건너뛴 성공으로 읽히지 않게, 비교까지 끝낸 셸만 verified 를 낸다. 상대 경로 부작용은 임시 디렉터리에 갇힌다
  verdict="$(cd "$dir" && env -i bash -c 'source "$1" > /dev/null 2>&1 || exit 1; shift
    while [ "$#" -gt 0 ]; do [ "${!1-}" = "$2" ] || exit 1; shift 2; done; printf verified' _ "$file" "${pairs[@]}")"
  rm -rf "$dir"
  [ "$verdict" = verified ] || { echo "[config-fixture] $file 의 ${pairs[*]} 를 맞추지 못함(source 실패·도중 종료·값 불일치)" >&2; exit 1; }
}

config_fixture_template() {
  local top
  top="$(git -C "$_config_fixture_root" rev-parse --show-toplevel 2>/dev/null)" \
    && [ "$top" -ef "$_config_fixture_root" ] \
    && git -C "$_config_fixture_root" show HEAD:.claude/skills/feature/config.sh \
    || { echo "[config-fixture] $_config_fixture_root 의 HEAD 에서 배포 설정 템플릿을 읽지 못함" >&2; return 1; }
}

config_fixture_reset() { # config-file
  config_fixture_write "$1" config_fixture_template \
    || { echo "[config-fixture] $1 을 배포 설정 템플릿으로 바꾸지 못함" >&2; exit 1; }
  # 템플릿 기본값은 기준선 사전 검사 켜짐이다 — 일반 스모크의 호출 순서가 기준선 실행으로 바뀌지 않게 끈다. 기준선 사례는 1 을 직접 넣는다
  config_fixture_set "$1" BASELINE_CHECK 0
}
