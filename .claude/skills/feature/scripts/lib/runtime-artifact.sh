#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/runtime-artifact.sh — Rust 런타임 실행 파일(bin/)의 경로·스테이징·manifest·검증
# 바이너리 이름, bin/ 위치, runtime-manifest.json 형식, ABI·기능 세대 상수와 그 검증은 이 파일만 안다.
# 로더 말고도 관리 명령(scripts/feature-skill.sh — 버전의 빌드·조립·검증)과 tests/run-smokes.sh 가 이 파일만 source 한다(프로젝트 설정 없이). 정의만 있고 실행문은 상수 대입뿐이다.
# 검증 실패는 반환 1 과 RUNTIME_ARTIFACT_DETAIL("<검사>: <내용>")이다. 검사는 manifest → 바이너리(존재·일반 파일·실행 권한·SHA-256·크기)
#   → 대상 OS/arch → --runtime-info(kind·abi·generation) 순으로 하고 첫 실패에서 멈춘다 — 해시가 다른 바이너리는 실행하지 않는다.
# 무결성은 manifest 대조와 실행 호환성 확인이다. 둘 다 바꿀 수 있는 공격자에 대한 보호(서명)는 아니다.
# 통과한 내용은 bin/ 옆 .runtime-gen-<세대 id>/ 에 읽기 전용 사본으로 고정하고(bin/ 과 같은 깊이 — 바이너리가 ../schemas 등을 자기 위치 기준으로 찾는다), --runtime-info 와 이후 실행(runtime_bin)은 그 사본을 쓴다 —
#   검증한 뒤 설치가 bin/ 을 바꿔도 이 프로세스는 검증한 바이트를 실행한다. 같은 내용이면 같은 사본을 다시 쓴다.
# 공용 버전 디렉터리(lib/paths.sh 의 shared)의 bin/ 은 사본을 만들지 않고 제자리에서 실행한다 — 설치된 버전에는 아무것도 쓰지 않는다. 대신 이 프로세스에서 처음 통과한 내용만
#   인정한다: 그 뒤 다른 내용은 그 자체로 유효해도 실행하지 않고 changed 로 거부한다(사용하는 쪽은 실행 직전에 runtime_artifact_verify 를 부른다).
# =============================================================
FEATURE_RUNTIME_ABI=1
FEATURE_RUNTIME_GENERATION=3
FEATURE_RUNTIME_MANIFEST_VERSION=1
FEATURE_RUNTIME_BINARIES="feature-contract feature-codex-app-server feature-watch"
FEATURE_RUNTIME_CODEC_CRATE="toon-format"

runtime_bin() { # name → stdout: 이 프로세스에서 $FEATURE_SKILL_DIR/bin 검증이 통과했으면 그 세대 사본의 경로, 아니면 설치 경로(PATH 를 찾지 않는다)
  if [ "${_RUNTIME_ARTIFACT_VERIFIED%%$'\n'*}" = "$FEATURE_SKILL_DIR/bin" ] && [ -n "${_RUNTIME_ARTIFACT_SNAPSHOT:-}" ]; then
    printf '%s\n' "$_RUNTIME_ARTIFACT_SNAPSHOT/$1"
  else
    printf '%s\n' "$FEATURE_SKILL_DIR/bin/$1"
  fi
}

runtime_artifact_build_output() { # repo-root 저장소-상대-경로 → 0 이면 스킬 런타임의 빌드 산출물(사본끼리 공유하면 한쪽의 교체가 다른 쪽을 망가뜨린다)
  case "$2" in
    .claude/skills/feature/bin|.claude/skills/feature/bin/*|.claude/skills/feature/.runtime-gen-*) return 0;;
    rust/target|rust/target/*) [ -f "$1/rust/crates/feature-contract/Cargo.toml" ];;   # 스킬 소스 저장소에서만 — 다른 프로젝트의 rust/target 은 그 프로젝트의 의존성이다
    *) return 1;;
  esac
}

runtime_artifact_build_output_parent() { # repo-root 저장소-상대-디렉터리 → 0 이면 그 아래가 빌드 산출물의 자리다(통째로 공유하지 않고 항목별로 나눈다). 아직 없어도 0 이다 — 검사가 새로 만들면 링크를 따라 원본에 쓰인다
  case ".claude/skills/feature/" in "$2"/*) return 0;; esac
  [ "$2" = rust ] && [ -f "$1/rust/crates/feature-contract/Cargo.toml" ]
}

runtime_artifact_sha() { # name → stdout: 마지막으로 통과한 검증이 본 그 실행 파일의 sha256(파일을 다시 읽지 않는다). 이 프로세스에서 $FEATURE_SKILL_DIR/bin 검증이 통과하지 않았으면 1
  local want="$1" name generation
  [ "${_RUNTIME_ARTIFACT_VERIFIED%%$'\n'*}" = "$FEATURE_SKILL_DIR/bin" ] || return 1
  generation="${_RUNTIME_ARTIFACT_VERIFIED#*$'\n'}"
  set -- $generation
  shift
  for name in $FEATURE_RUNTIME_BINARIES; do
    [ "$name" != "$want" ] || { printf '%s\n' "$1"; return 0; }
    shift
  done
  return 1
}

_runtime_artifact_sha256() { # file → stdout: hex
  { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } < "$1" | awk '{print $1}'
}

_runtime_artifact_generation() { # dir → stdout: manifest 와 바이너리들(FEATURE_RUNTIME_BINARIES 순서)의 sha256. 하나라도 못 읽으면 1
  # 계약 명령마다 두 번(bin/ 과 사본) 도는 빠른 경로다 — 파일마다 해시 프로세스를 띄우지 않고 한 번에 읽는다(상대 이름이라 출력 이름이 이스케이프되지 않는다)
  local name names=() out
  for name in runtime-manifest.json $FEATURE_RUNTIME_BINARIES; do
    [ -f "$1/$name" ] && [ ! -L "$1/$name" ] || return 1
    names+=("$name")
  done
  # pipefail: 해시 명령이 실패하면 형식이 맞는 줄을 냈어도 셸 옵션과 무관하게 1 이다
  out="$(set -o pipefail; cd "$1" && { if command -v sha256sum >/dev/null 2>&1; then sha256sum "${names[@]}"; else shasum -a 256 "${names[@]}"; fi; } 2>/dev/null \
    | awk -v n="${#names[@]}" 'length($1) != 64 || $1 ~ /[^0-9a-f]/ { bad = 1 } { h = h (NR > 1 ? " " : "") $1 } END { if (bad || NR != n) exit 1; print h }')" || return 1
  printf '%s\n' "$out"
}

_runtime_artifact_executables_ok() { # dir — 두 바이너리가 일반 파일이고 실행 권한이 있으면 0
  local name
  for name in $FEATURE_RUNTIME_BINARIES; do
    [ -f "$1/$name" ] && [ ! -L "$1/$name" ] && [ -x "$1/$name" ] || return 1
  done
}

_runtime_artifact_parent() { # path → _RUNTIME_ARTIFACT_PARENT 에 dirname 과 같은 값. 계약 명령마다 도는 빠른 경로라 프로세스를 띄우지 않는다
  local p="$1"
  case "$p" in *[!/]*) ;; '') _RUNTIME_ARTIFACT_PARENT=.; return;; *) _RUNTIME_ARTIFACT_PARENT=/; return;; esac
  while [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  case "$p" in */*) ;; *) _RUNTIME_ARTIFACT_PARENT=.; return;; esac
  p="${p%/*}"
  while [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  _RUNTIME_ARTIFACT_PARENT="${p:-/}"
}

_runtime_artifact_snapshot_id() { # generation → _RUNTIME_ARTIFACT_ID: 사본 이름(generation 문자열 sha256 의 앞 16자). generation 만으로 정해지므로
  # 같은 프로세스에서 같은 generation 이면 다시 해시하지 않는다. 사본을 찾는 쪽이 서브셸이어도 이 값을 물려받도록 runtime_artifact_verify 가 먼저 부른다
  # 해시 명령·형식 실패는 1 로 돌려주고 값을 남기지 않는다 — 맨 대입이면 set -e 호출자의 셸이 끝나고, 빈 값이면 이름이 `.runtime-gen-` 인 사본을 만든다
  [ "${_RUNTIME_ARTIFACT_ID_OF:-}" = "$1" ] && [ -n "${_RUNTIME_ARTIFACT_ID:-}" ] && return 0
  local id
  _RUNTIME_ARTIFACT_ID=""; _RUNTIME_ARTIFACT_ID_OF=""
  id="$(set -o pipefail; printf '%s' "$1" | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | cut -c1-16)" || return 1
  [[ "$id" =~ ^[0-9a-f]{16}$ ]] || return 1
  _RUNTIME_ARTIFACT_ID="$id"; _RUNTIME_ARTIFACT_ID_OF="$1"
}

_runtime_artifact_snapshot() { # dir generation → stdout: 그 내용의 읽기 전용 사본 디렉터리. 사본의 내용이 generation 과 다르면 1
  local base id snap tmp name
  _runtime_artifact_parent "$1"; base="$_RUNTIME_ARTIFACT_PARENT"
  _runtime_artifact_snapshot_id "$2" || return 1; id="$_RUNTIME_ARTIFACT_ID"
  snap="$base/.runtime-gen-$id"
  if [ ! -d "$snap" ]; then
    tmp="$(mktemp -d "$base/.runtime-gen-tmp.XXXXXX")" || return 1
    for name in runtime-manifest.json $FEATURE_RUNTIME_BINARIES; do
      cp "$1/$name" "$tmp/$name" || return 1
    done
    chmod 555 "$tmp"/feature-* && chmod 444 "$tmp/runtime-manifest.json" || return 1
    mv "$tmp" "$snap" 2>/dev/null || [ -d "$snap" ] || return 1
  fi
  _runtime_artifact_executables_ok "$snap" && [ "$(_runtime_artifact_generation "$snap")" = "$2" ] || return 1
  printf '%s\n' "$snap"
}

_runtime_artifact_in_place() { # dir — 공용 버전 디렉터리의 bin/ 이면 0. lib/paths.sh 없이 이 파일만 source 하는 설치 도구는 버전을 다루지 않는다
  declare -F feature_runtime_layout >/dev/null && _runtime_artifact_parent "$1" && [ "$(feature_runtime_layout "$_RUNTIME_ARTIFACT_PARENT")" = shared ]
}

_runtime_artifact_run_dir() { # dir generation → stdout: 검증한 내용을 실행할 디렉터리(사본, 공용 버전이면 그 자신). 처음 통과한 내용과 다르면 1
  _runtime_artifact_in_place "$1" || { _runtime_artifact_snapshot "$1" "$2"; return; }
  case "${_RUNTIME_ARTIFACT_FIRST:-}" in
    "$1"$'\n'"$2") ;;
    "$1"$'\n'*) return 1 ;;
  esac
  printf '%s\n' "$1"
}

_runtime_artifact_host_matches() { # target-triple — 이 호스트의 OS/arch 용이면 0
  local arch os
  arch="$(command -p uname -m)"; os="$(command -p uname -s)"   # PATH 의 uname 스텁에 흔들리지 않게 시스템 uname 을 쓴다
  [ "$arch" != arm64 ] || arch=aarch64
  case "$os" in Darwin) os=apple-darwin;; Linux) os=linux;; esac
  case "$1" in "$arch"-*"$os"*) return 0;; esac
  return 1
}

runtime_artifact_stage_build() { # rust-dir dest-dir — cargo build --locked --release 가 끝난 workspace 의 두 바이너리를 복사하고 manifest 를 쓴다
  local rust_dir="$1" dest="$2" name file rustc_version target lock codec_version codec_source codec_checksum codec_license binaries='{}'
  rustc_version="$(cd "$rust_dir" && rustc -V)" && target="$(cd "$rust_dir" && rustc -vV | sed -n 's/^host: //p')" && [ -n "$target" ] \
    || { RUNTIME_ARTIFACT_DETAIL="stage: rustc version/host unreadable in $rust_dir"; return 1; }
  lock="$(awk -v crate="$FEATURE_RUNTIME_CODEC_CRATE" '
    /^\[\[package\]\]/ { if (found) exit; name = "" }
    /^name = / { name = $3; gsub(/"/, "", name) }
    name == crate && /^(version|source|checksum) = / { v = $3; gsub(/"/, "", v); printf "%s\t", v; found = 1 }
  ' "$rust_dir/Cargo.lock")"
  IFS=$'\t' read -r codec_version codec_source codec_checksum <<< "$lock"
  [ -n "$codec_version" ] && [ -n "$codec_source" ] && [ -n "$codec_checksum" ] \
    || { RUNTIME_ARTIFACT_DETAIL="stage: $FEATURE_RUNTIME_CODEC_CRATE version/source/checksum not in $rust_dir/Cargo.lock"; return 1; }
  codec_license="$(cd "$rust_dir" && cargo metadata --locked --format-version 1 --filter-platform "$target" \
    | jq -r --arg n "$FEATURE_RUNTIME_CODEC_CRATE" --arg v "$codec_version" '[.packages[] | select(.name == $n and .version == $v) | .license][0] // empty')" \
    && [ -n "$codec_license" ] || { RUNTIME_ARTIFACT_DETAIL="stage: $FEATURE_RUNTIME_CODEC_CRATE license unreadable from cargo metadata"; return 1; }
  mkdir -p "$dest" || { RUNTIME_ARTIFACT_DETAIL="stage: cannot create $dest"; return 1; }
  for name in $FEATURE_RUNTIME_BINARIES; do
    file="$rust_dir/target/release/$name"
    cp "$file" "$dest/$name" || { RUNTIME_ARTIFACT_DETAIL="stage: cannot copy $file"; return 1; }
    binaries="$(jq -c --arg n "$name" --arg sha "$(_runtime_artifact_sha256 "$dest/$name")" --argjson size "$(wc -c < "$dest/$name" | tr -d ' ')" \
      '.[$n] = {sha256: $sha, size: $size}' <<< "$binaries")" || { RUNTIME_ARTIFACT_DETAIL="stage: cannot hash $dest/$name"; return 1; }
  done
  jq -n --argjson mv "$FEATURE_RUNTIME_MANIFEST_VERSION" --argjson abi "$FEATURE_RUNTIME_ABI" --argjson gen "$FEATURE_RUNTIME_GENERATION" \
    --arg rustc "$rustc_version" --arg target "$target" --argjson binaries "$binaries" \
    --arg crate "$FEATURE_RUNTIME_CODEC_CRATE" --arg version "$codec_version" --arg license "$codec_license" --arg source "$codec_source" --arg checksum "$codec_checksum" \
    '{manifest_version: $mv, abi: $abi, generation: $gen, rustc: $rustc, target: $target, binaries: $binaries,
      codec: {crate: $crate, version: $version, license: $license, source: $source, checksum: $checksum}}' > "$dest/runtime-manifest.json.tmp" \
    && mv -f "$dest/runtime-manifest.json.tmp" "$dest/runtime-manifest.json" || { RUNTIME_ARTIFACT_DETAIL="stage: cannot write $dest/runtime-manifest.json"; return 1; }
}

runtime_artifact_copy() { # runtime-dir dest-dir — 바이너리와 manifest 를 바꾸지 않고 복사한다(권한·내용 보정 없음)
  local name
  mkdir -p "$2" || { RUNTIME_ARTIFACT_DETAIL="copy: cannot create $2"; return 1; }
  for name in $FEATURE_RUNTIME_BINARIES runtime-manifest.json; do
    cp -p "$1/$name" "$2/$name" || { RUNTIME_ARTIFACT_DETAIL="copy: cannot copy $1/$name"; return 1; }
  done
}

runtime_artifact_verify() { # bin-dir → 0 유효 | 1 무효(RUNTIME_ARTIFACT_DETAIL)
  # 통과는 디렉터리 경로가 아니라 그때의 내용(manifest·바이너리 sha256)과 그 사본에 묶는다 — 같은 내용이고 실행 권한·사본이 온전하면 --runtime-info 실행을 건너뛴다
  local dir="$1" manifest="$1/runtime-manifest.json" name file want got info target generation snap mf ri i=0 nb fast=0 mv=() rv=()
  generation="$(_runtime_artifact_generation "$dir")" || generation=""
  [ -z "$generation" ] || _runtime_artifact_snapshot_id "$generation" || generation=""
  if [ -n "$generation" ] && [ "${_RUNTIME_ARTIFACT_VERIFIED:-}" = "$dir"$'\n'"$generation" ] && _runtime_artifact_executables_ok "$dir" \
     && [ "$(_runtime_artifact_run_dir "$dir" "$generation" 2>/dev/null)" = "${_RUNTIME_ARTIFACT_SNAPSHOT:-}" ]; then
    return 0
  fi
  _RUNTIME_ARTIFACT_VERIFIED=""; _RUNTIME_ARTIFACT_SNAPSHOT=""
  RUNTIME_ARTIFACT_DETAIL=""
  # manifest 판독은 jq 한 번으로 한다(새 프로세스마다 도는 첫 검증이라 필드마다 jq 를 띄우지 않는다). 형식 검사 둘의 결과와, 그 뒤에 쓰는 값(manifest_version·abi·generation·target,
  # 바이너리마다 sha256·size)을 `jq -r` 이 찍던 모양 그대로 한 줄씩 낸다. 값이 단순하지 않거나(줄바꿈 문자열·배열·객체) jq 가 실패하면 fast=0 — 아래는 종전처럼 검사마다 jq 를 불러
  # 진단 문구까지 같다
  mf="$(jq -r --arg crate "$FEATURE_RUNTIME_CODEC_CRATE" --arg names "$FEATURE_RUNTIME_BINARIES" '
      def flat: if type == "string" then (if test("\n") then error("complex") else . end) elif type == "array" or type == "object" then error("complex") else tojson end;
      . as $m
      | if ((.manifest_version | type) == "number" and (.abi | type) == "number" and (.generation | type) == "number"
            and (.target | type) == "string" and (.binaries | type) == "object") | not then "C1"
        elif ((.rustc | type) == "string" and (.rustc | length) > 0 and (.codec | type) == "object"
            and .codec.crate == $crate and ([.codec.version, .codec.license, .codec.source] | all(type == "string" and length > 0))
            and (.codec.checksum | type) == "string" and (.codec.checksum | test("^[0-9a-f]{64}$"))) | not then "C2"
        else "OK", (.manifest_version | flat), (.abi | flat), (.generation | flat), (.target | flat),
             ($names | split(" ")[] | . as $n | ($m.binaries[$n].sha256 // "" | flat), ($m.binaries[$n].size // "" | flat))
        end' "$manifest" 2>/dev/null)" && while IFS= read -r got; do mv+=("$got"); done <<< "$mf"
  nb=0; for name in $FEATURE_RUNTIME_BINARIES; do nb=$((nb + 1)); done
  case "${mv[0]:-}" in
    C1) [ "${#mv[@]}" = 1 ] && fast=1;;
    C2) [ "${#mv[@]}" = 1 ] && fast=1;;
    OK) [ "${#mv[@]}" = "$(( 5 + 2 * nb ))" ] && fast=1;;
  esac
  if [ "$fast" = 1 ]; then
    [ "${mv[0]}" != C1 ] || { RUNTIME_ARTIFACT_DETAIL="manifest: $manifest missing or unparsable"; return 1; }
    [ "${mv[0]}" != C2 ] || { RUNTIME_ARTIFACT_DETAIL="manifest: $manifest lacks a valid rustc or codec provenance (crate, version, license, source, checksum)"; return 1; }
  else
    jq -e '(.manifest_version | type) == "number" and (.abi | type) == "number" and (.generation | type) == "number"
           and (.target | type) == "string" and (.binaries | type) == "object"' "$manifest" > /dev/null 2>&1 \
      || { RUNTIME_ARTIFACT_DETAIL="manifest: $manifest missing or unparsable"; return 1; }
    jq -e --arg crate "$FEATURE_RUNTIME_CODEC_CRATE" '(.rustc | type) == "string" and (.rustc | length) > 0 and (.codec | type) == "object"
           and .codec.crate == $crate and ([.codec.version, .codec.license, .codec.source] | all(type == "string" and length > 0))
           and (.codec.checksum | type) == "string" and (.codec.checksum | test("^[0-9a-f]{64}$"))' "$manifest" > /dev/null 2>&1 \
      || { RUNTIME_ARTIFACT_DETAIL="manifest: $manifest lacks a valid rustc or codec provenance (crate, version, license, source, checksum)"; return 1; }
  fi
  if [ "$fast" = 1 ]; then got="${mv[1]}"; else got="$(jq -r .manifest_version "$manifest")"; fi
  [ "$got" = "$FEATURE_RUNTIME_MANIFEST_VERSION" ] || { RUNTIME_ARTIFACT_DETAIL="manifest: manifest_version $got, expected $FEATURE_RUNTIME_MANIFEST_VERSION"; return 1; }
  if [ "$fast" = 1 ]; then got="${mv[2]}"; else got="$(jq -r .abi "$manifest")"; fi
  [ "$got" = "$FEATURE_RUNTIME_ABI" ] || { RUNTIME_ARTIFACT_DETAIL="abi: manifest abi $got, expected $FEATURE_RUNTIME_ABI"; return 1; }
  if [ "$fast" = 1 ]; then got="${mv[3]}"; else got="$(jq -r .generation "$manifest")"; fi
  [ "$got" = "$FEATURE_RUNTIME_GENERATION" ] || { RUNTIME_ARTIFACT_DETAIL="generation: manifest generation $got, expected $FEATURE_RUNTIME_GENERATION"; return 1; }
  for name in $FEATURE_RUNTIME_BINARIES; do
    file="$dir/$name"
    [ -e "$file" ] || [ -L "$file" ] || { RUNTIME_ARTIFACT_DETAIL="presence: $file missing"; return 1; }
    [ -f "$file" ] && [ ! -L "$file" ] || { RUNTIME_ARTIFACT_DETAIL="regular: $file is not a regular file"; return 1; }
    [ -x "$file" ] || { RUNTIME_ARTIFACT_DETAIL="executable: $file is not executable"; return 1; }
    if [ "$fast" = 1 ]; then want="${mv[$(( 5 + 2 * i ))]}"; else want="$(jq -r --arg n "$name" '.binaries[$n].sha256 // ""' "$manifest")"; fi
    got="$(_runtime_artifact_sha256 "$file")"
    [ -n "$want" ] && [ "$got" = "$want" ] || { RUNTIME_ARTIFACT_DETAIL="sha256: $file is ${got:-unreadable}, manifest ${want:-missing}"; return 1; }
    if [ "$fast" = 1 ]; then want="${mv[$(( 6 + 2 * i ))]}"; else want="$(jq -r --arg n "$name" '.binaries[$n].size // ""' "$manifest")"; fi
    got="$(wc -c < "$file" | tr -d ' ')"
    [ "$got" = "$want" ] || { RUNTIME_ARTIFACT_DETAIL="size: $file is $got bytes, manifest ${want:-missing}"; return 1; }
    i=$((i + 1))
  done
  if [ "$fast" = 1 ]; then target="${mv[4]}"; else target="$(jq -r .target "$manifest")"; fi
  _runtime_artifact_host_matches "$target" || { RUNTIME_ARTIFACT_DETAIL="target: built for $target, host is $(command -p uname -s) $(command -p uname -m)"; return 1; }
  [ -n "$generation" ] && snap="$(_runtime_artifact_run_dir "$dir" "$generation")" \
    || { _runtime_artifact_parent "$dir"
         RUNTIME_ARTIFACT_DETAIL="changed: $dir was replaced during verification or its verified copy $_RUNTIME_ARTIFACT_PARENT/.runtime-gen-* is unusable"
         ! _runtime_artifact_in_place "$dir" || RUNTIME_ARTIFACT_DETAIL="changed: $dir no longer holds the content first verified in this process"
         return 1; }
  for name in $FEATURE_RUNTIME_BINARIES; do
    file="$snap/$name"
    info="$("$file" --runtime-info < /dev/null 2>/dev/null)" || { RUNTIME_ARTIFACT_DETAIL="runtime-info: $file --runtime-info failed or printed no JSON object"; return 1; }
    # 객체 한 개이고 kind·abi·generation 이 단순한 값이면 jq 한 번으로 읽는다. 그 밖(객체 아님·여러 값·복잡한 값·jq 실패)은 종전처럼 검사마다 jq 를 부른다
    rv=(); ri="$(jq -r 'def flat: if type == "string" then (if test("\n") then error("complex") else . end) elif type == "array" or type == "object" then error("complex") else tojson end;
        if type == "object" then "OBJ", (.kind | flat), (.abi | flat), (.generation | flat) else "NOT" end' <<< "$info" 2>/dev/null)" \
      && while IFS= read -r got; do rv+=("$got"); done <<< "$ri"
    if [ "${#rv[@]}" = 1 ] && [ "${rv[0]}" = NOT ]; then
      RUNTIME_ARTIFACT_DETAIL="runtime-info: $file --runtime-info failed or printed no JSON object"; return 1
    elif [ "${#rv[@]}" != 4 ] || [ "${rv[0]}" != OBJ ]; then
      jq -e 'type == "object"' <<< "$info" > /dev/null 2>&1 \
        || { RUNTIME_ARTIFACT_DETAIL="runtime-info: $file --runtime-info failed or printed no JSON object"; return 1; }
      rv=(OBJ "$(jq -r .kind <<< "$info")" "$(jq -r .abi <<< "$info")" "$(jq -r .generation <<< "$info")")
    fi
    got="${rv[1]}"
    [ "$got" = "$name" ] || { RUNTIME_ARTIFACT_DETAIL="kind: $file reports kind $got"; return 1; }
    got="${rv[2]}"
    [ "$got" = "$FEATURE_RUNTIME_ABI" ] || { RUNTIME_ARTIFACT_DETAIL="abi: $file reports abi $got, expected $FEATURE_RUNTIME_ABI"; return 1; }
    got="${rv[3]}"
    [ "$got" = "$FEATURE_RUNTIME_GENERATION" ] || { RUNTIME_ARTIFACT_DETAIL="generation: $file reports generation $got, expected $FEATURE_RUNTIME_GENERATION"; return 1; }
  done
  _RUNTIME_ARTIFACT_VERIFIED="$dir"$'\n'"$generation"; _RUNTIME_ARTIFACT_SNAPSHOT="$snap"
  _RUNTIME_ARTIFACT_FIRST="$_RUNTIME_ARTIFACT_VERIFIED"
}
