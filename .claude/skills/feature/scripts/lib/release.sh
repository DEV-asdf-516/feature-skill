#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/release.sh — 공용 런타임의 버전 디렉터리: 저장소 루트·버전 id·조립·release-manifest.json 쓰기와 검증
# Rust 바이너리와 runtime-manifest.json 은 lib/runtime-artifact.sh 가, 배치와 경로는 lib/paths.sh 가 안다(단독으로 쓸 때는 둘을 함께 source 한다). 정의와 상수뿐이다.
# manifest 는 자신을 뺀 모든 파일의 경로·sha256·권한과 모든 디렉터리의 경로·권한이다. 같은 커밋을 다시 설치하면 같은 바이트여야 한다(피처 결속이 그 해시를 기억한다) —
#   그래서 빌드 시각·조립 위치처럼 설치마다 달라지는 값은 적지 않는다.
# 검증 실패는 반환 1 과 RELEASE_DETAIL("<검사>: <내용>")이다. 순서: manifest → 파일 목록(경로 순 첫 차이) → OS/arch → 디렉터리 이름 → 그 버전의 runtime_artifact_verify.
# Rust 실행 파일의 ABI·기능 세대·목록은 버전마다 다를 수 있어 그 버전의 모듈만 판정한다 — 실행 중인 버전의 상수로 다른 버전을 재면 멀쩡한 버전을 손상으로 본다.
# =============================================================
RELEASE_MANIFEST_VERSION=1
RELEASE_SOURCE="feature-skill"

release_home() { # → stdout: 저장소 루트
  printf '%s\n' "${FEATURE_SKILL_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/feature-skill}"
}

_release_host() { # → stdout: "<os> <arch>". PATH 의 uname 스텁에 흔들리지 않게 시스템 uname 을 쓴다
  local arch; arch="$(command -p uname -m)"
  [ "$arch" != arm64 ] || arch=aarch64
  printf '%s %s\n' "$(command -p uname -s | tr '[:upper:]' '[:lower:]')" "$arch"
}

release_version_id() { # commit → stdout: <commit>-<os>-<arch>. 커밋 해시 전체가 아니면 1
  local host
  [[ "$1" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || { RELEASE_DETAIL="version: '$1' is not a full commit hash"; return 1; }
  host="$(_release_host)"
  printf '%s-%s-%s\n' "$1" "${host% *}" "${host#* }"
}

release_ids() { # versions-dir → stdout: 설치된 버전 id(한 줄에 하나, 이름 순). 버전 id 모양이 아닌 이름은 버전이 아니다
  local path
  for path in "$1"/*/; do
    path="${path%/}"
    [[ "${path##*/}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})-[a-z0-9]+-[a-z0-9_]+$ ]] && [ -d "$path" ] && printf '%s\n' "${path##*/}"
  done
  return 0
}

release_find() { # versions-dir prefix → RELEASE_FOUND: 그 접두사의 유일한 버전 id. 없거나 둘 이상이면 1(RELEASE_DETAIL)
  local id found=()
  RELEASE_FOUND=""; RELEASE_DETAIL=""
  while IFS= read -r id; do
    [ "$id" != "$2" ] || { RELEASE_FOUND="$id"; return 0; }
    case "$id" in "$2"*) found+=("$id") ;; esac
  done < <(release_ids "$1")
  [ -n "$2" ] && [ "${#found[@]}" -gt 0 ] || { RELEASE_DETAIL="version: no installed version starts with '$2'"; return 1; }
  [ "${#found[@]}" = 1 ] || { RELEASE_DETAIL="version: '$2' is ambiguous: ${found[*]}"; return 1; }
  RELEASE_FOUND="${found[0]}"
}

# 이관이 "배포된 그대로의 파일"과 "사용자가 고친 파일"을 소스 저장소 없이 가르는 근거다. 병합에서만 생긴 내용도 빠지지 않게 부모마다 비교한다(-m).
release_shipped_files() { # source-repo commit → stdout: "<경로>\t<blob id>" — 그 커밋과 모든 조상이 관리 경로에 둔 적이 있는 내용
  (
    set -o pipefail
    git -C "$1" rev-list "$2" \
      | git -C "$1" -c core.quotePath=false diff-tree --stdin -r -m --root --raw --no-abbrev --no-renames --no-commit-id -- \
          .claude/skills/feature/ .claude/skills/feature-patch/ .claude/hooks/ feature-live \
      | awk -F'\t' '{ split($1, meta, " ") } meta[2] ~ /^1[02]0/ { print $2 "\t" meta[4] }' | LC_ALL=C sort -u
  )
}

_release_mode() { # 상대 경로 → stdout: 설치 권한. 원본의 권한 비트가 아니라 경로로 정한다(umask·내보내기 방법과 무관하게 같은 manifest)
  case "$1" in
    scripts/lib/*|templates/project/config.sh) echo 444 ;;
    bin/feature-*|scripts/*.sh|scripts/feature-live|hooks/*.sh|templates/project/*.sh) echo 555 ;;
    *) echo 444 ;;
  esac
}

# 디렉터리를 포함한 모든 항목을 "<경로>\t<권한>\t<sha256 | directory | not-regular | unreadable>" 로 낸다. 루트는 "."다. 목록은 한 번, 해시는 한 프로세스에서 계산한다.
_release_listing() { # dir
  (
    cd "$1" || exit 1
    export LC_ALL=C
    tab=$'\t'
    if stat -c %a . >/dev/null 2>&1; then stat_args=(-c "%a$tab%F$tab%n"); else stat_args=(-f "%Lp$tab%HT$tab%N"); fi
    if command -v sha256sum >/dev/null 2>&1; then hasher=(sha256sum); else hasher=(shasum -a 256); fi
    entries="$(find . -exec stat "${stat_args[@]}" {} +)" || exit 1
    {
      printf '%s\n' "$entries" | awk -F'\t' 'tolower($2) ~ /^regular/ { print $3 }' | tr '\n' '\0' | xargs -0 "${hasher[@]}" 2>/dev/null
      echo
      printf '%s\n' "$entries"
    } | awk -F'\t' '
      !listing && $0 == "" { listing = 1; next }
      !listing { sha[substr($0, 67)] = substr($0, 1, 64); next }
      {
        state = (tolower($2) ~ /^regular/) ? (($3 in sha) ? sha[$3] : "unreadable") : ((tolower($2) ~ /^directory/) ? "directory" : "not-regular")
        print (($3 == ".") ? "." : substr($3, 3)) "\t" $1 "\t" state
      }' | sort
  )
}

release_assemble() { # source-tree bin-dir commit commit-time shipped-list dest → 검증할 수 있는 버전 디렉터리. source-tree 에는 커밋된 파일만 있어야 한다
  local tree="$1" bin="$2" commit="$3" commit_time="$4" shipped="$5" dest="$6" skill="$1/.claude/skills/feature"
  local version host entry from to name missing="" files dirs
  RELEASE_DETAIL=""
  version="$(release_version_id "$commit")" || { RELEASE_DETAIL="version: '$commit' is not a full commit hash"; return 1; }
  host="$(_release_host)"
  [ ! -e "$dest" ] || { RELEASE_DETAIL="assemble: $dest already exists"; return 1; }
  mkdir -p "$dest/hooks" || { RELEASE_DETAIL="assemble: cannot create $dest"; return 1; }
  for entry in SKILL.md scripts prompts schemas references agents templates; do
    cp -R "$skill/$entry" "$dest/$entry" || { RELEASE_DETAIL="assemble: cannot copy $skill/$entry"; return 1; }
  done
  for name in $(grep -oE 'references/[A-Za-z0-9._-]+\.md' "$dest/SKILL.md" | LC_ALL=C sort -u); do
    [ -s "$dest/$name" ] || missing="$missing $name"
  done
  [ -z "$missing" ] || { RELEASE_DETAIL="references: SKILL.md names missing documents:$missing"; return 1; }
  grep -qE 'references/[A-Za-z0-9._-]+\.md' "$dest/SKILL.md" || { RELEASE_DETAIL="references: SKILL.md names no reference document"; return 1; }

  mkdir -p "$dest/templates/project" "$dest/templates/feature-patch" || { RELEASE_DETAIL="assemble: cannot create $dest/templates"; return 1; }
  while read -r from to; do
    cp "$tree/$from" "$dest/$to" || { RELEASE_DETAIL="assemble: cannot copy $tree/$from"; return 1; }
  done <<'FILES'
.claude/hooks/compact_recovery.sh hooks/compact_recovery.sh
.claude/hooks/feature_native_agent.sh hooks/feature_native_agent.sh
.claude/hooks/feature_native_wake.sh hooks/feature_native_wake.sh
.claude/hooks/feature_continuation_notice.sh hooks/feature_continuation_notice.sh
feature-live scripts/feature-live
.claude/skills/feature-patch/SKILL.md templates/feature-patch/SKILL.md
.claude/skills/feature/config.sh templates/project/config.sh
.claude/settings.json templates/project/settings.json
.codex/hooks.json templates/project/hooks.json
.codex/hooks/worker_guard.sh templates/project/worker_guard.sh
.claude/hooks/core_rules.md templates/project/core_rules.md
.claude/hooks/inject_conventions.sh templates/project/inject_conventions.sh
.claude/hooks/pre_bash_guard.sh templates/project/pre_bash_guard.sh
FILES
  if [ -f "$tree/.claude/hooks/feature_watch_question.sh" ]; then
    cp "$tree/.claude/hooks/feature_watch_question.sh" "$dest/templates/project/feature_watch_question.sh" \
      || { RELEASE_DETAIL="assemble: cannot copy question hook"; return 1; }
  fi
  cp "$shipped" "$dest/templates/shipped-files.tsv" || { RELEASE_DETAIL="assemble: cannot copy $shipped"; return 1; }
  runtime_artifact_copy "$bin" "$dest/bin" || { RELEASE_DETAIL="artifact: $RUNTIME_ARTIFACT_DETAIL"; return 1; }

  while IFS= read -r name; do
    chmod "$(_release_mode "${name#"$dest"/}")" "$name" || { RELEASE_DETAIL="assemble: cannot chmod $name"; return 1; }
  done < <(find "$dest" -type f)
  # 디렉터리의 권한은 아래에서 555 로 바꾸므로 목록의 현재 값이 아니라 설치될 값을 적는다
  files="$(_release_listing "$dest" | jq -Rn '[inputs | split("\t") | select(.[2] != "directory") | {path: .[0], sha256: .[2], mode: .[1]}]')" \
    && dirs="$(_release_listing "$dest" | jq -Rn '[inputs | split("\t") | select(.[2] == "directory") | {path: .[0], mode: "555"}]')" \
    && jq -n --argjson mv "$RELEASE_MANIFEST_VERSION" --arg id "$version" --arg commit "$commit" --arg os "${host% *}" --arg arch "${host#* }" \
      --arg source "$RELEASE_SOURCE" --arg time "$commit_time" --argjson files "$files" --argjson dirs "$dirs" \
      '{manifest_version: $mv, version_id: $id, commit: $commit, os: $os, arch: $arch, source: $source, commit_time: $time, files: $files, directories: $dirs}' > "$dest/release-manifest.json" \
    && chmod 444 "$dest/release-manifest.json" && find "$dest" -type d -exec chmod 555 {} + \
    || { RELEASE_DETAIL="assemble: cannot write $dest/release-manifest.json"; return 1; }
}

_release_first_difference() { # dir → stdout: manifest 의 files 와 실제 파일의 차이 중 경로 순으로 첫 번째("<검사>: <내용>"). 같으면 빈 값, 목록을 못 만들면 1
  local expected actual
  expected="$(jq -r '(.files[] | [.path, .mode, .sha256]), (.directories[] | [.path, .mode, "directory"]) | @tsv' "$1/release-manifest.json")" && actual="$(_release_listing "$1")" || return 1
  { printf '%s\n' "$expected"; echo; printf '%s\n' "$actual"; } | LC_ALL=C awk -F'\t' '
    !listing && $0 == "" { listing = 1; next }
    !listing { mode[$1] = $2; sha[$1] = $3; next }
    $1 == "release-manifest.json" { next }
    !($1 in sha) { print $1 "\tadditional: " $1 " is not in release-manifest.json"; next }
    { seen[$1] = 1 }
    $3 == "not-regular" { print $1 "\tregular: " $1 " is not a regular file or directory"; next }
    ($3 == "directory") != (sha[$1] == "directory") { print $1 "\ttype: " $1 " is " (($3 == "directory") ? "a directory" : "a file") ", manifest has " ((sha[$1] == "directory") ? "a directory" : "a file"); next }
    $2 != mode[$1] { print $1 "\tmode: " $1 " is " $2 ", manifest " mode[$1]; next }
    $3 != sha[$1] { print $1 "\tsha256: " $1 " is " $3 ", manifest " sha[$1] }
    END { for (path in sha) if (!(path in seen)) print path "\tmissing: " path " is in release-manifest.json but not in the version" }' \
    | LC_ALL=C sort | awk -F'\t' 'NR == 1 { print $2 }'
}

_release_artifact_detail() { # version-dir → 0 유효 | 1 과 stdout 의 사유. 파일 목록·해시가 모두 맞은 뒤에만 부른다 — 그 버전의 모듈과 실행 파일을 실행한다
  env -i PATH="$PATH" HOME="${HOME:-}" TMPDIR="${TMPDIR:-/tmp}" bash -c '
    source "$1/scripts/lib/paths.sh" && source "$1/scripts/lib/runtime-artifact.sh" || { echo "modules: cannot load $1/scripts/lib"; exit 1; }
    runtime_artifact_verify "$1/bin" || { printf "%s\n" "$RUNTIME_ARTIFACT_DETAIL"; exit 1; }' _ "$1" < /dev/null
}

release_verify() { # version-dir [staged-name] → 0 유효 | 1 무효(RELEASE_DETAIL). 아무것도 쓰지 않는다. staged-name 은 versions/ 의 같은 부모에서 이름만 바꿔 들어올 스테이징 디렉터리의 현재 이름이다
  local manifest="$1/release-manifest.json" version host
  RELEASE_DETAIL=""
  [ -f "$manifest" ] && [ ! -L "$manifest" ] && jq -e --argjson mv "$RELEASE_MANIFEST_VERSION" '
      .manifest_version == $mv and ([.version_id, .commit, .os, .arch, .source, .commit_time] | all(type == "string" and length > 0))
      and .version_id == "\(.commit)-\(.os)-\(.arch)" and (.files | type) == "array" and (.files | length) > 0
      and all(.files[]; [.path, .sha256, .mode] | all(type == "string" and length > 0))
      and (.directories | type) == "array" and (.directories | length) > 0 and all(.directories[]; [.path, .mode] | all(type == "string" and length > 0))
      and any(.files[]; .path == "bin/runtime-manifest.json")' "$manifest" >/dev/null 2>&1 \
    || { RELEASE_DETAIL="manifest: $manifest is missing, unparsable or not of format $RELEASE_MANIFEST_VERSION"; return 1; }
  RELEASE_DETAIL="$(_release_first_difference "$1")" || { RELEASE_DETAIL="listing: cannot list the files of $1"; return 1; }
  [ -z "$RELEASE_DETAIL" ] || return 1
  host="$(_release_host)"
  jq -e --arg os "${host% *}" --arg arch "${host#* }" '.os == $os and .arch == $arch' "$manifest" >/dev/null \
    || { RELEASE_DETAIL="host: built for $(jq -r '"\(.os) \(.arch)"' "$manifest"), host is $host"; return 1; }
  version="$(jq -r .version_id "$manifest")"
  [ "$(basename "$1")" = "${2:-$version}" ] && { [ -z "${2:-}" ] || [ "${2#.$version.}" != "$2" ]; } \
    || { RELEASE_DETAIL="name: directory $(basename "$1") does not match version id $version"; return 1; }
  if [ "$1" = "${FEATURE_SKILL_DIR:-}" ]; then   # 실행 중인 버전은 이 프로세스에서 본다 — runtime_bin 과 실행 직전의 재확인이 그 결과를 쓴다
    runtime_artifact_verify "$1/bin" || { RELEASE_DETAIL="artifact: $RUNTIME_ARTIFACT_DETAIL"; return 1; }
  else
    RELEASE_DETAIL="$(_release_artifact_detail "$1")" || { RELEASE_DETAIL="artifact: ${RELEASE_DETAIL:-the check of $1/bin did not finish}"; return 1; }
  fi
}

# 러너와 직접 시작한 루프·단독 명령이 로더를 읽기 전에 프로세스당 한 번 부른다 — 손상된 버전의 모듈을 실행하거나 무언가를 쓰기 전에 멈춘다.
# 부르는 쪽은 검증 모듈 셋(paths·runtime-artifact·release)을 읽기 전에 그 해시를 manifest 와 직접 대조한다 — 빠지거나 바뀐 검증 모듈은 자신을 검증할 수 없다.
release_entry_verify() { # runtime-dir → FEATURE_LAYOUT FEATURE_SKILL_DIR. 프로젝트 사본이면 검증할 것이 없다
  feature_paths_runtime "$1"
  [ "$FEATURE_LAYOUT" = shared ] || return 0
  release_verify "$FEATURE_SKILL_DIR" && return 0
  echo "[FAIL] RUNTIME_VERSION_INVALID: $RELEASE_DETAIL (런타임 $FEATURE_SKILL_DIR) — 설치된 버전이 손상됐다. 아무것도 쓰지 않았고 다른 버전으로 대신하지 않는다" >&2
  exit 1
}
