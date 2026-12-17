#!/usr/bin/env bash
# =============================================================
# 스모크: Rust 런타임 산출물(bin/ — feature-contract·feature-codex-app-server·feature-watch·runtime-manifest.json)의 자기 기술·manifest·검증 — 모델 호출 없음
# 파일 경로: tests/smoke-runtime-artifact.sh
# 사용법: bash tests/run-smokes.sh smoke-runtime-artifact   (런타임은 run-smokes 가 한 번 빌드·스테이징한다 — 이 스모크는 빌드하지 않는다)
#
# 사례:
#   R1 빈 디렉터리에서 두 바이너리의 --runtime-info: JSON 한 줄·exit 0·stderr 없음·파일을 만들지 않음, kind·abi·generation(+계약 버전·codec / hook gate·record) 이 manifest 와 맞음
#   R2 manifest: manifest_version·rustc·target·바이너리별 sha256·size 가 실제 파일과 같고, codec 출처가 rust/Cargo.lock 과 같음
#   R3 결함마다 검사 이름으로 거부: 한 바이트 변경(sha256)·manifest 없음/깨짐(manifest)·바이너리 없음(presence)·디렉터리(regular)·실행 권한 없음(executable)·
#      크기 불일치(size)·다른 OS/arch(target)·manifest abi/generation(abi/generation)·--runtime-info 실패(runtime-info)·kind/abi/generation 이 다른 stub
#   R4 공급망: Cargo.lock·rust-toolchain.toml 고정, 빌드는 --locked, rust/target·bin/ 은 git 무시·미추적
#   R5 스테이징된 런타임 없이 단독 실행한 스모크는 run-smokes 안내로 실패하고 빌드하지 않음
#   R7 한 프로세스에서 통과한 뒤 바이너리가 바뀌거나(같은 inode 수정·교체) 실행 권한이 빠지면 다시 검사해 거부하고, runtime_artifact_sha 는 검증한 내용의 sha 만 보고,
#      runtime_bin 은 검증한 읽기 전용 사본(.runtime-gen-<id>/)을 가리켜 검증 뒤 bin/ 이 교체돼도 검증한 바이트를 실행
#   R7s 공용 버전 디렉터리(release-manifest.json 이 있음)의 bin/ 은 사본 없이 제자리에서 실행하고, 처음 통과한 뒤의 다른 내용은 그 자체로 유효해도 changed 로 거부해 실행하지 않는다
#   R7c R7s 의 고정은 프로세스마다 다시 선다 — 부모가 통과시킨 뒤 띄운 자식도 자기 첫 검증에서 내용을 고정해, 그 뒤 manifest 까지 맞춘 교체를 changed 로 거부한다
#   R8 해시 명령이 실패하면(exit 7 — 출력 없음·형식이 틀린 해시·형식이 맞는 해시) 셸 옵션(pipefail·errexit) 네 조합 모두에서 generation 은 거부, 사본 id 는 1·값 없음,
#      검증은 통과하지 않는다. 실제 호출부처럼 조건문으로 부른 셸은 끝나지 않는다
#   R6 러너 G0 — 유효한 런타임은 G0 를 지나고(DESIGN_MISSING), manifest 없음·바이너리 없음·한 바이트 변경·실행 권한 없음·다른 arch manifest·
#      다른 기능 세대를 보고하는 바이너리(새 scripts/ + 옛 바이너리)·다른 세대를 기대하는 scripts/(옛 scripts/ + 새 바이너리)는 모델 호출 0회로
#      exit 1 ENV_ERROR RUNTIME_ARTIFACT_INVALID(실패한 검사 이름·사본의 복구 방법 안내), CODEX_APP_SERVER_NODE_BIN 이 없는 경로여도 막히지 않고 node 를 실행하지 않는다
# =============================================================
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/config-fixture.sh"
source "$ROOT/tests/runtime-fixture.sh"
RT="$FEATURE_SMOKE_RUNTIME_DIR"
ARTIFACT_LIB="$ROOT/.claude/skills/feature/scripts/lib/runtime-artifact.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke-runtime-artifact-XXXXXX")"
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
ok() { echo "ok: $*"; }
MANIFEST="$RT/runtime-manifest.json"

# ---- R1. --runtime-info
EMPTY="$WORK/empty"; mkdir -p "$EMPTY"
for name in feature-contract feature-codex-app-server feature-watch; do
  out="$(cd "$EMPTY" && "$RT/$name" --runtime-info 2> "$WORK/$name.err")"; rc=$?
  [ "$rc" = 0 ] && [ ! -s "$WORK/$name.err" ] && [ "$(printf '%s\n' "$out" | grep -c .)" = 1 ] && jq -e 'type == "object"' <<< "$out" > /dev/null \
    && ok "R1: $name --runtime-info 는 JSON 한 줄·exit 0·stderr 없음" || fail "R1: $name --runtime-info rc=$rc out=$out err=$(cat "$WORK/$name.err")"
  jq -e --arg k "$name" --slurpfile m "$MANIFEST" '.kind == $k and .abi == $m[0].abi and .generation == $m[0].generation' <<< "$out" > /dev/null \
    && ok "R1: $name kind·abi·generation 이 manifest 와 같음" || fail "R1: $name 자기 기술이 manifest 와 다름: $out"
  case "$name" in
    feature-contract) want='{"kind":"feature-contract","abi":1,"generation":2,"schema_version":1,"canon_version":1,"checker_version":1,"toon":"4.4.0","codec":{"crate":"toon-format","version":"0.7.0"},"contract_schema_versions":[1,2]}'
      jq -e --slurpfile m "$MANIFEST" '.codec.crate == $m[0].codec.crate and .codec.version == $m[0].codec.version' <<< "$out" > /dev/null \
        && ok "R1: feature-contract codec 이 manifest 의 codec 과 같음" || fail "R1: feature-contract codec 이 manifest 와 다름: $out";;
    feature-watch) want='{"kind":"feature-watch","abi":1,"generation":2}';;
    *) want='{"kind":"feature-codex-app-server","abi":1,"generation":2,"hook_gate":3,"record_version":1,"runtime_version":"1"}';;
  esac
  [ "$out" = "$want" ] && ok "R1: $name 출력 바이트가 계약과 같음" || fail "R1: $name 출력 '$out' ≠ '$want'"
done
[ -z "$(ls -A "$EMPTY")" ] && ok "R1: 실행 디렉터리에 파일을 만들지 않음" || fail "R1: 빈 디렉터리에 파일이 생김: $(ls -A "$EMPTY")"

# ---- R2. manifest
for name in feature-contract feature-codex-app-server feature-watch; do
  sha="$({ if command -v sha256sum > /dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } < "$RT/$name" | awk '{print $1}')"
  size="$(wc -c < "$RT/$name" | tr -d ' ')"
  jq -e --arg n "$name" --arg sha "$sha" --argjson size "$size" '.binaries[$n] == {sha256: $sha, size: $size}' "$MANIFEST" > /dev/null \
    && ok "R2: manifest 의 $name sha256·size 가 실제 파일과 같음" || fail "R2: manifest 의 $name 기록 불일치"
done
lock_entry="$(grep -A3 '^name = "toon-format"$' "$ROOT/rust/Cargo.lock")"
lock_value() { sed -n "s/^$1 = \"\\(.*\\)\"\$/\\1/p" <<< "$lock_entry"; }
jq -e --arg v "$(lock_value version)" --arg s "$(lock_value source)" --arg c "$(lock_value checksum)" \
  '.manifest_version == 1 and (.rustc | startswith("rustc ")) and (.target | length > 0)
   and .codec == {crate: "toon-format", version: $v, license: "MIT", source: $s, checksum: $c} and $v == "0.7.0"' "$MANIFEST" > /dev/null \
  && ok "R2: manifest_version·rustc·target·codec 출처가 Cargo.lock 과 같음" || fail "R2: manifest 기록 불일치: $(cat "$MANIFEST")"

# ---- R3. 결함별 검증 거부 — 사례마다 새 사본과 새 프로세스(검증 통과의 프로세스 내 기억을 쓰지 않는다)
verify_detail() { # dir → stdout: 검증 결과(OK 또는 RUNTIME_ARTIFACT_DETAIL)
  bash -c 'source "$1"; if runtime_artifact_verify "$2"; then echo OK; else echo "$RUNTIME_ARTIFACT_DETAIL"; fi' _ "$ARTIFACT_LIB" "$1"
}
fresh() { # name → stdout: 런타임 사본 디렉터리
  local d="$WORK/case-$1"; mkdir -p "$d" && cp -p "$RT"/* "$d/" && printf '%s' "$d"
}
set_manifest() { # dir jq-filter [args...]
  local d="$1" f="$2"; shift 2
  jq "$@" "$f" "$d/runtime-manifest.json" > "$d/m.tmp" && mv "$d/m.tmp" "$d/runtime-manifest.json"
}
stub() { # dir name runtime-info-json [exit] — 바이너리를 stub 로 바꾸고 manifest 의 sha256·size 를 맞춘다(무결성은 통과, 실행 호환성만 다르다)
  local d="$1" n="$2" sha size
  printf '#!/bin/sh\nprintf "%%s\\n" %q\nexit %s\n' "$3" "${4:-0}" > "$d/$n"; chmod +x "$d/$n"
  sha="$({ if command -v sha256sum > /dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } < "$d/$n" | awk '{print $1}')"; size="$(wc -c < "$d/$n" | tr -d ' ')"
  set_manifest "$d" '.binaries[$n] = {sha256: $sha, size: $size}' --arg n "$n" --arg sha "$sha" --argjson size "$size"
}
expect() { # label dir check-name
  local got; got="$(verify_detail "$2")"
  case "$got" in "$3: "*) ok "R3: $1 → $3";; *) fail "R3: $1 — '$3' 기대, 결과: $got";; esac
}
[ "$(verify_detail "$(fresh valid)")" = OK ] && ok "R3: 손대지 않은 사본은 통과" || fail "R3: 손대지 않은 사본이 거부됨: $(verify_detail "$WORK/case-valid")"
d="$(fresh byte)"; printf 'X' | dd of="$d/feature-codex-app-server" bs=1 seek=200 conv=notrunc 2> /dev/null; expect "한 바이트 변경" "$d" sha256
d="$(fresh no-manifest)"; mv "$d/runtime-manifest.json" "$d/held.json"; expect "manifest 없음" "$d" manifest
d="$(fresh bad-manifest)"; printf '{"abi":' > "$d/runtime-manifest.json"; expect "manifest 깨짐" "$d" manifest
d="$(fresh no-binary)"; mv "$d/feature-contract" "$d/held"; expect "바이너리 없음" "$d" presence
d="$(fresh dir-binary)"; mv "$d/feature-contract" "$d/held"; mkdir "$d/feature-contract"; expect "바이너리 자리에 디렉터리" "$d" regular
d="$(fresh noexec)"; chmod -x "$d/feature-contract"; expect "실행 권한 없음" "$d" executable
d="$(fresh size)"; set_manifest "$d" '.binaries["feature-contract"].size += 1'; expect "manifest 크기 불일치" "$d" size
case "$(uname -m)" in arm64|aarch64) other=x86_64-unknown-linux-gnu;; *) other=aarch64-apple-darwin;; esac
d="$(fresh arch)"; set_manifest "$d" '.target = $t' --arg t "$other"; expect "다른 OS/arch manifest($other)" "$d" target
d="$(fresh m-abi)"; set_manifest "$d" '.abi = 2'; expect "manifest abi 2" "$d" abi
d="$(fresh m-gen)"; set_manifest "$d" '.generation = 1'; expect "manifest generation 1(이전 세대)" "$d" generation
d="$(fresh no-rustc)"; set_manifest "$d" 'del(.rustc)'; expect "manifest rustc 없음" "$d" manifest
d="$(fresh no-codec)"; set_manifest "$d" 'del(.codec)'; expect "manifest codec 출처 없음" "$d" manifest
d="$(fresh bad-codec-sum)"; set_manifest "$d" '.codec.checksum = "xyz"'; expect "manifest codec checksum 형식 오류" "$d" manifest
d="$(fresh bad-codec-lic)"; set_manifest "$d" '.codec.license = 1'; expect "manifest codec license 형식 오류" "$d" manifest
d="$(fresh info-fail)"; stub "$d" feature-contract '' 3; expect "--runtime-info 실패" "$d" runtime-info
d="$(fresh kind)"; stub "$d" feature-codex-app-server '{"kind":"feature-contract","abi":1,"generation":2}'; expect "다른 kind stub" "$d" kind
d="$(fresh abi)"; stub "$d" feature-contract '{"kind":"feature-contract","abi":2,"generation":2}'; expect "abi 2 stub" "$d" abi
d="$(fresh gen)"; stub "$d" feature-codex-app-server '{"kind":"feature-codex-app-server","abi":1,"generation":1}'; expect "generation 1 stub(이전 세대)" "$d" generation

# ---- R7. 한 프로세스 안의 재검증 — 통과는 경로가 아니라 내용에 묶인다(같은 inode 를 바꾼 경우·교체한 경우 모두 다시 검사)
R7_SKILL="$WORK/r7-skill"; mkdir -p "$R7_SKILL/bin" && cp -p "$RT"/* "$R7_SKILL/bin/"
r7="$(FEATURE_SKILL_DIR="$R7_SKILL" bash -c '
  source "$1"; d="$FEATURE_SKILL_DIR/bin"
  runtime_artifact_verify "$d" || { echo "first: $RUNTIME_ARTIFACT_DETAIL"; exit; }
  first_sha="$(runtime_artifact_sha feature-contract)"
  cp -p "$d/feature-contract" "$d/held"
  printf X | dd of="$d/feature-contract" bs=1 seek=100 conv=notrunc 2> /dev/null
  if runtime_artifact_verify "$d"; then echo "in-place: cached pass"; exit; fi
  case "$RUNTIME_ARTIFACT_DETAIL" in sha256:*) ;; *) echo "in-place: $RUNTIME_ARTIFACT_DETAIL"; exit;; esac
  runtime_artifact_sha feature-contract > /dev/null && { echo "sha: reported after a failed verify"; exit; }
  mv -f "$d/held" "$d/feature-contract"
  runtime_artifact_verify "$d" || { echo "restored: $RUNTIME_ARTIFACT_DETAIL"; exit; }
  [ "$(runtime_artifact_sha feature-contract)" = "$first_sha" ] || { echo "sha: differs from the verified file"; exit; }
  chmod -x "$d/feature-contract"
  if runtime_artifact_verify "$d"; then echo "chmod: cached pass after losing the executable bit"; exit; fi
  case "$RUNTIME_ARTIFACT_DETAIL" in executable:*) ;; *) echo "chmod: $RUNTIME_ARTIFACT_DETAIL"; exit;; esac
  chmod +x "$d/feature-contract"
  runtime_artifact_verify "$d" || { echo "chmod restored: $RUNTIME_ARTIFACT_DETAIL"; exit; }
  case "$(runtime_bin feature-contract)" in "$FEATURE_SKILL_DIR/.runtime-gen-"*/feature-contract) ;; *) echo "runtime_bin: not the verified copy: $(runtime_bin feature-contract)"; exit;; esac
  printf "#!/bin/sh\necho swapped\n" > "$d/swap"; chmod +x "$d/swap"; mv -f "$d/swap" "$d/feature-contract"
  info="$("$(runtime_bin feature-contract)" --runtime-info 2>/dev/null)"
  [ "$(jq -r .kind <<< "$info" 2>/dev/null)" = feature-contract ] || { echo "swap: ran the replaced binary: $info"; exit; }
  echo OK' _ "$ARTIFACT_LIB")"
[ "$r7" = OK ] && ok "R7: 같은 프로세스에서 통과 뒤 바뀐 바이너리(sha256)·실행 권한 제거(executable)를 다시 검사해 거부, 되돌리면 통과·검증한 sha 보고, 검증 뒤 bin/ 이 교체돼도 검증한 사본을 실행" || fail "R7: $r7"

# ---- R7s. 같은 재검증의 공용 배치 짝 — 사본(.runtime-gen-*)을 만들지 않는다
R7S_VERSION="$WORK/r7s-version"; mkdir -p "$R7S_VERSION/bin" && cp -p "$RT"/* "$R7S_VERSION/bin/" && echo '{}' > "$R7S_VERSION/release-manifest.json"
R7S_SWAP="$(fresh r7s-swap)"; stub "$R7S_SWAP" feature-contract '{"kind":"feature-contract","abi":1,"generation":2}' "\$(touch $WORK/r7s-ran; echo 0)"
[ "$(verify_detail "$R7S_SWAP")" = OK ] && [ -e "$WORK/r7s-ran" ] || fail "R7s: 전제 — 바꿔 넣을 런타임이 그 자체로 유효하지 않거나 실행 흔적을 남기지 않음: $(verify_detail "$R7S_SWAP")"
mv "$WORK/r7s-ran" "$WORK/r7s-ran.premise"
r7s="$(FEATURE_SKILL_DIR="$R7S_VERSION" bash -c '
  source "$(dirname "$1")/paths.sh"; source "$1"; good="$2"; swap="$3"; d="$FEATURE_SKILL_DIR/bin"
  runtime_artifact_verify "$d" || { echo "first: $RUNTIME_ARTIFACT_DETAIL"; exit; }
  [ "$(runtime_bin feature-contract)" = "$d/feature-contract" ] || { echo "runtime_bin: $(runtime_bin feature-contract)"; exit; }
  runtime_artifact_verify "$d" || { echo "again: $RUNTIME_ARTIFACT_DETAIL"; exit; }
  expect_refused() { # step check
    if runtime_artifact_verify "$d"; then echo "$1: passed"; exit; fi
    case "$RUNTIME_ARTIFACT_DETAIL" in "$2":*) ;; *) echo "$1: $RUNTIME_ARTIFACT_DETAIL"; exit;; esac
  }
  chmod -x "$d/feature-contract"; expect_refused chmod executable
  cp -p "$swap/feature-contract" "$d/"; expect_refused "binary swap" sha256
  cp -p "$swap/runtime-manifest.json" "$d/"; expect_refused "self-consistent swap" changed
  cp -p "$good"/* "$d/"
  runtime_artifact_verify "$d" || { echo "restored: $RUNTIME_ARTIFACT_DETAIL"; exit; }
  echo OK' _ "$ARTIFACT_LIB" "$RT" "$R7S_SWAP")"
[ ! -e "$WORK/r7s-ran" ] || fail "R7s: 처음 통과한 뒤 바꿔 넣은 바이너리가 실행됨"
[ "$r7s" = OK ] && [ -z "$(find "$R7S_VERSION" -name '.runtime-gen-*')" ] \
  && ok "R7s: 공용 버전 — 제자리 실행·사본 없음, 실행 권한 제거(executable)·교체(sha256)·manifest 까지 맞춘 교체(changed)를 실행 없이 거부, 되돌리면 통과" || fail "R7s: $r7s $(ls -A "$R7S_VERSION")"

# ---- R7c. 자식 프로세스의 세대 고정 — 부모의 통과가 자식의 첫 고정을 대신하지 않는다
R7C_VERSION="$WORK/r7c-version"; mkdir -p "$R7C_VERSION/bin" && cp -p "$RT"/* "$R7C_VERSION/bin/" && echo '{}' > "$R7C_VERSION/release-manifest.json"
r7c="$(FEATURE_SKILL_DIR="$R7C_VERSION" bash -c '
  source "$(dirname "$1")/paths.sh"; source "$1"
  runtime_artifact_verify "$FEATURE_SKILL_DIR/bin" || { echo "parent: $RUNTIME_ARTIFACT_DETAIL"; exit; }
  bash -c '"'"'
    source "$(dirname "$1")/paths.sh"; source "$1"; d="$FEATURE_SKILL_DIR/bin"
    runtime_artifact_verify "$d" || { echo "child first: $RUNTIME_ARTIFACT_DETAIL"; exit; }
    cp -p "$2/feature-contract" "$2/runtime-manifest.json" "$d/"
    if runtime_artifact_verify "$d"; then echo "child swap: passed"; exit; fi
    case "$RUNTIME_ARTIFACT_DETAIL" in changed:*) echo OK;; *) echo "child swap: $RUNTIME_ARTIFACT_DETAIL";; esac
  '"'"' _ "$1" "$2"' _ "$ARTIFACT_LIB" "$R7S_SWAP")"
[ "$r7c" = OK ] && ok "R7c: 부모가 통과시킨 뒤 띄운 자식도 자기 첫 내용에 고정해 manifest 까지 맞춘 교체를 changed 로 거부" || fail "R7c: $r7c"

# ---- R8. 해시 명령 실패(exit 7 — 출력 없음·형식이 틀린 해시·형식이 맞는 해시) × 셸 옵션 네 조합에서 실패 쪽으로 닫힌다:
#      generation 은 거부, 사본 id 는 1 을 돌려주고 값을 남기지 않는다, 검증은 통과하지 않는다(조건문으로 부른 셸은 계속 돈다). 정상 해시면 사본 id 는 16자 hex
mkdir -p "$WORK/r8"
printf '%s\n' '#!/bin/sh' '[ $# -eq 0 ] && cat >/dev/null' 'H=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef' \
  'case "$R8_MODE" in none) exit 7;; short) h=deadbeef;; *) h=$H;; esac' \
  'if [ $# -eq 0 ]; then echo "$h  -"; else for f; do echo "$h  $f"; done; fi; exit 7' > "$WORK/r8/sha256sum"
chmod +x "$WORK/r8/sha256sum"; cp -p "$WORK/r8/sha256sum" "$WORK/r8/shasum"
r8=""
for mode in none short valid; do for opts in : "set -o pipefail" "set -e" "set -e -o pipefail"; do
  got="$(R8_MODE=$mode PATH="$WORK/r8:$PATH" bash -c "$opts"'
    source "$(dirname "$1")/paths.sh"; source "$1"
    _runtime_artifact_generation "$2" > /dev/null && echo gen-accepted
    _runtime_artifact_snapshot_id "some-generation" && echo id-accepted
    [ -z "$_RUNTIME_ARTIFACT_ID" ] || echo id-left
    runtime_artifact_verify "$2" && echo verify-passed
    echo alive' _ "$ARTIFACT_LIB" "$RT" 2>/dev/null)"
  [ "$got" = alive ] || r8="$r8 [$mode/$opts: $(echo $got)]"
done; done
id_ok="$(bash -c 'source "$(dirname "$1")/paths.sh"; source "$1"; _runtime_artifact_snapshot_id "some-generation" && printf %s "$_RUNTIME_ARTIFACT_ID"' _ "$ARTIFACT_LIB")"
[[ "$id_ok" =~ ^[0-9a-f]{16}$ ]] || r8="$r8 [정상 해시의 사본 id: '$id_ok']"
[ -z "$r8" ] && ok "R8: 해시 명령 실패 × 셸 옵션 12조합에서 generation 거부·사본 id 1·검증 미통과, 조건문으로 부른 셸은 계속 돎. 정상 해시의 사본 id 는 16자 hex" || fail "R8:$r8"

# ---- R4. 공급망·추적
[ -f "$ROOT/rust/Cargo.lock" ] && ! git -C "$ROOT" check-ignore -q rust/Cargo.lock && ok "R4: rust/Cargo.lock 이 있고 무시되지 않음" || fail "R4: rust/Cargo.lock 없음 또는 git 무시"
grep -qx 'channel = "1.100.1"' "$ROOT/rust/rust-toolchain.toml" && ok "R4: toolchain 고정" || fail "R4: rust-toolchain.toml 의 channel 고정 없음"
grep -q 'toon-format = { version = "=0.7.0", default-features = false }' "$ROOT/rust/Cargo.toml" && ok "R4: codec crate =0.7.0·기본 기능 끔" || fail "R4: toon-format 고정 선언 없음"
grep -q 'cargo build --locked --release' "$ROOT/.claude/skills/feature/scripts/lib/manage/store.sh" && ! grep -q 'cargo build' "$ROOT/install.sh" && grep -q '"build --locked --release"' "$ROOT/tests/run-smokes.sh" \
  && ok "R4: 버전 설치(feature-skill update)·run-smokes 빌드는 --locked" || fail "R4: --locked 없는 빌드"
git -C "$ROOT" check-ignore -q rust/target/release/feature-contract && git -C "$ROOT" check-ignore -q .claude/skills/feature/bin/feature-contract \
  && ok "R4: rust/target·bin/ 은 git 무시" || fail "R4: 빌드 산출물이 git 무시 대상이 아님"
[ -z "$(git -C "$ROOT" ls-files rust/target .claude/skills/feature/bin)" ] && ok "R4: 바이너리·target 미추적" || fail "R4: 추적되는 빌드 산출물: $(git -C "$ROOT" ls-files rust/target .claude/skills/feature/bin)"

# ---- R5. 스테이징된 런타임 없는 단독 실행 — 안내로 실패, 빌드하지 않음
LONE="$WORK/lone"; mkdir -p "$LONE/tests" "$LONE/.claude/skills/feature/scripts/lib" "$LONE/fakebin"
cp "$ROOT/tests/runtime-fixture.sh" "$LONE/tests/"; cp "$ARTIFACT_LIB" "$LONE/.claude/skills/feature/scripts/lib/"
printf '#!/usr/bin/env bash\nsource "$(dirname "$0")/runtime-fixture.sh"\necho reached\n' > "$LONE/tests/smoke-lone.sh"
printf '#!/usr/bin/env bash\ntouch %q\nexit 0\n' "$LONE/cargo-called" > "$LONE/fakebin/cargo"; chmod +x "$LONE/fakebin/cargo"
out="$(env -u FEATURE_SMOKE_RUNTIME_DIR PATH="$LONE/fakebin:$PATH" bash "$LONE/tests/smoke-lone.sh" 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'run tests/run-smokes.sh' <<< "$out" && ! grep -q reached <<< "$out" && ok "R5: 단독 스모크는 run-smokes 안내로 exit 1" || fail "R5: rc=$rc out=$out"
[ ! -e "$LONE/cargo-called" ] && [ ! -e "$LONE/.claude/skills/feature/bin" ] && ok "R5: 빌드·스테이징하지 않음" || fail "R5: 단독 스모크가 cargo 를 부르거나 bin/ 을 만들었다"

# ---- R6. 러너 G0 — 실제 feature-run.sh 를 스킬 사본으로 돌린다(모델 CLI 는 호출 기록만 남기는 stub)
PROJ="$WORK/g0/proj"; mkdir -p "$PROJ/.claude/hooks" "$PROJ/.claude/skills" "$WORK/g0/bin"
PROJ="$(cd "$PROJ" && pwd -P)"
cp -R "$ROOT/.claude/skills/feature" "$PROJ/.claude/skills/feature" && config_fixture_reset "$PROJ/.claude/skills/feature/config.sh"
G0_SKILL="$PROJ/.claude/skills/feature"
mkdir -p "$G0_SKILL/bin" && cp -p "$RT"/* "$G0_SKILL/bin/"
echo "core rules" > "$PROJ/.claude/hooks/core_rules.md"; printf '{"hooks":{}}\n' > "$PROJ/.claude/settings.json"
for cli in claude codex node; do printf '#!/bin/sh\necho "%s $*" >> %q\nexit 1\n' "$cli" "$WORK/g0/calls" > "$WORK/g0/bin/$cli"; chmod +x "$WORK/g0/bin/$cli"; done
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$WORK/g0/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$WORK/g0/bin/codex\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/" "$G0_SKILL/config.sh"
( cd "$PROJ" && git init -q -b main && printf '.agent-work/\n.claude/\n' > .gitignore && echo base > a.txt && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline )
g0_run() { # → exit, 로그 $WORK/g0/run.log. PATH 앞의 node 는 호출 기록만 남기는 stub 이다
  (cd "$PROJ" && env CODEX_APP_SERVER_NODE_BIN="$WORK/g0/no-such-node" PATH="$WORK/g0/bin:$PATH" bash "$G0_SKILL/scripts/feature-run.sh" --feature g0) > "$WORK/g0/run.log" 2>&1
  echo $?
}
g0_reset() { cp -p "$RT"/* "$G0_SKILL/bin/"; chmod +x "$G0_SKILL/bin/feature-contract" "$G0_SKILL/bin/feature-codex-app-server" "$G0_SKILL/bin/feature-watch"; cp -p "$ARTIFACT_LIB" "$G0_SKILL/scripts/lib/runtime-artifact.sh"; }
g0_expect() { # label check-name
  local rc; rc="$(g0_run)"
  [ "$rc" = 1 ] && grep -q "ENV_ERROR: RUNTIME_ARTIFACT_INVALID: $2: " "$WORK/g0/run.log" && grep -q 'feature-skill init 을 실행하거나, 사본이 나온 커밋의 install.sh 로 사본을 복원한다' "$WORK/g0/run.log" \
    && [ "$(jq -r .reason "$WORK/g0/proj-feature-g0/.agent-work/run-state.json" 2>/dev/null)" = ENV_ERROR ] \
    && ok "R6: $1 → G0 ENV_ERROR RUNTIME_ARTIFACT_INVALID($2)" || fail "R6: $1 — exit $rc, $(grep -m1 'ENV_ERROR' "$WORK/g0/run.log" || tail -3 "$WORK/g0/run.log")"
  g0_reset
}
rc="$(g0_run)"
[ "$rc" = 3 ] && grep -q DESIGN_MISSING "$WORK/g0/run.log" && ! grep -q RUNTIME_ARTIFACT_INVALID "$WORK/g0/run.log" \
  && ok "R6: 유효한 런타임은 G0 를 지나 DESIGN_MISSING(CODEX_APP_SERVER_NODE_BIN 이 없는 경로여도)" || fail "R6: 유효한 런타임 — exit $rc, $(tail -3 "$WORK/g0/run.log")"
mv "$G0_SKILL/bin/runtime-manifest.json" "$WORK/g0/held.json"; g0_expect "manifest 없음" manifest
mv "$G0_SKILL/bin/feature-contract" "$WORK/g0/held"; g0_expect "feature-contract 없음" presence
printf 'X' | dd of="$G0_SKILL/bin/feature-contract" bs=1 seek=100 conv=notrunc 2> /dev/null; g0_expect "한 바이트 바꾼 feature-contract" sha256
chmod -x "$G0_SKILL/bin/feature-codex-app-server"; g0_expect "실행 권한 없는 feature-codex-app-server" executable
set_manifest "$G0_SKILL/bin" '.target = $t' --arg t "$other"; g0_expect "다른 arch manifest($other)" target
stub "$G0_SKILL/bin" feature-contract '{"kind":"feature-contract","abi":1,"generation":0}'; g0_expect "새 scripts/ + 다른 세대를 보고하는 바이너리" generation
sed -i.bak 's/^FEATURE_RUNTIME_GENERATION=.*/FEATURE_RUNTIME_GENERATION=1/' "$G0_SKILL/scripts/lib/runtime-artifact.sh"; g0_expect "다른 세대를 기대하는 scripts/ + 새 바이너리" generation
[ ! -s "$WORK/g0/calls" ] && ok "R6: 모델 CLI·node 호출 0회" || fail "R6: 모델 CLI 또는 node 가 호출됨: $(cat "$WORK/g0/calls")"

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails (작업 디렉터리: $WORK)"; exit 1; }
echo "smoke-runtime-artifact: 모두 통과"
