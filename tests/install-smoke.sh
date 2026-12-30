#!/usr/bin/env bash
# =============================================================
# 설치 스모크 — install.sh(첫 설치·반복·실패)와 feature-skill init 의 등록 검사, 그리고 런타임 문서·훅·가드·로그·리뷰의 검사. LLM CLI 호출 없음
# 사용법: bash tests/run-smokes.sh install-smoke
#   A·B 절은 임시 홈과 install.sh 를 커밋한 임시 소스 저장소에서, 3절부터는 tests/embedded-install.sh 가 만든 프로젝트 사본에서 돈다. init·status 자체의 사례는 tests/smoke-project-init.sh 다
#   8절부터의 런타임 검사는 tests/smoke-live-log.sh(8·9) · smoke-review-loop-scope.sh(10·11) · smoke-regression-approval-gate.sh(12) ·
#   smoke-usage-recorder.sh(13) · smoke-prompt-docs-contract.sh(14·15) 에 있다. 공용 준비: tests/install-smoke-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-smoke-fixture.sh"

# ---------- 설치 사례의 준비: 임시 홈·저장소(store)와, install.sh 를 커밋한 임시 소스 저장소 ----------
# install.sh 는 소스 저장소의 main 커밋을 설치한다 — 이 작업 트리의 install.sh 를 그대로 부르면 커밋하지 않은 지금 내용을 볼 수 없다.
# 실제 빌드(A4)는 사용자의 Rust toolchain 을 쓴다 — 홈을 돌리기 전에 그 위치를 고정한다.
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
OUTER_HOME="$HOME"; OUTER_STORE="${FEATURE_SKILL_HOME-}"; OUTER_PATH="$PATH"
shared_layout_home "$SCRATCH/user"
STORE="$FEATURE_SKILL_HOME"; MAIN="$SCRATCH/source"
shared_layout_repository "$MAIN" TEST_CMD CHANGE_ME LINT_CMD CHANGE_ME || fail "소스 저장소 준비 실패"
git -C "$MAIN" checkout -q main
CALLS="$SCRATCH/calls"; : > "$CALLS"; export CALLS
TOOLS="$SCRATCH/tools"; mkdir -p "$TOOLS"
cat > "$TOOLS/cargo" <<EOF
#!/usr/bin/env bash
case "\$1" in metadata) printf '%s\n' '{"packages":[{"name":"toon-format","version":"0.7.0","license":"MIT"}]}'; exit 0;; esac
echo "cargo \$*" >> "\$CALLS"
[ -z "\${FAKE_CARGO_FAIL:-}" ] || { echo "fake cargo: build error" >&2; exit 101; }
mkdir -p "\$CARGO_TARGET_DIR/release" && cp "$FEATURE_SMOKE_RUNTIME_DIR"/feature-* "\$CARGO_TARGET_DIR/release/"
EOF
printf '#!/usr/bin/env bash\ncase "$1" in -vV) echo "host: ${FAKE_RUSTC_HOST:-%s}";; *) echo "rustc 0.0.0 (fake)";; esac\n' "$(jq -r .target "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")" > "$TOOLS/rustc"
for cli in claude codex; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TOOLS/$cli"; done
chmod +x "$TOOLS"/*
export PATH="$TOOLS:$PATH"
OUT="$SCRATCH/install.out"
install_from() { # checkout args… → RC, 출력 $OUT
  local checkout="$1"; shift
  RC=0; (shared_layout_manage "$checkout/install.sh" "$@") > "$OUT" 2>&1 < /dev/null || RC=$?
}
init_at() { # project → RC, 출력 $OUT. 설치된 기본 버전의 init
  RC=0; (cd "$SCRATCH" && shared_layout_manage "$STORE/bin/feature-skill" init "$1") > "$OUT" 2>&1 < /dev/null || RC=$?
}
version_of() { release_version_id "$(git -C "$1" rev-parse "$2")"; } # repo ref
default_version() { readlink "$STORE/current" | sed 's|^versions/||'; }
if stat -c %Y / >/dev/null 2>&1; then STAT=(-c '%Y %a %n'); else STAT=(-f '%m %Lp %N'); fi
state_of() { # path… → 파일·링크의 목록·권한·시각·내용의 해시(디렉터리의 시각은 잠금이 지나가며 바뀐다)
  local path
  for path in "$@"; do
    [ -e "$path" ] || { echo "absent $path"; continue; }
    (cd "$path" && { find . ! -type d -exec stat "${STAT[@]}" {} + ; find . -type l -exec readlink {} \; ; find . -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort)
  done | shasum -a 256
}

# ---------- A1. 첫 설치(프로젝트 없음) — 커밋하지 않은 변경이 있는 체크아웃에서 main 의 커밋만 ----------
echo "커밋하지 않은 변경" >> "$MAIN/.claude/skills/feature/SKILL.md"; echo x > "$MAIN/.claude/skills/feature/scripts/uncommitted.sh"
install_from "$MAIN" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR"
VERSION_A="$(version_of "$MAIN" main)"; INSTALLED="$STORE/versions/$VERSION_A"
[ "$RC" = 0 ] && [ "$(default_version)" = "$VERSION_A" ] && [ "$(jq -r .source "$STORE/source.json")" = "$MAIN" ] || fail "A1: 첫 설치가 이 체크아웃의 main 을 기본 버전으로 만들지 못함(rc $RC): $(cat "$OUT")"
[ ! -e "$INSTALLED/scripts/uncommitted.sh" ] && ! grep -q '커밋하지 않은 변경' "$INSTALLED/SKILL.md" || fail "A1: 커밋하지 않은 변경이 설치됨"
for name in feature feature-patch; do grep -qF "$STORE/bin/feature-skill" "$CLAUDE_CONFIG_DIR/skills/$name/SKILL.md" || fail "A1: 공용 진입 문서 /$name 이 없음"; done
[ ! -s "$CALLS" ] || fail "A1: --runtime-dir 인데 빌드하거나 모델 CLI 를 부름: $(cat "$CALLS")"
# 참조 문서(references/): SKILL.md 가 분기 직전에 읽으라고 가리키는 파일이 전부 설치돼야 한다.
# 목록의 세 출처(SKILL.md 언급 / 소스 references/ 실제 파일 / 러너의 SKILL_REFERENCE_FILES)가 서로 같아야 한다 — 하나만 고치면 여기서 실패한다.
refs_in_skill="$(grep -oE 'references/[A-Za-z0-9._-]+\.md' "$SRC_SKILL/SKILL.md" | sed 's|references/||' | sort -u | paste -sd' ' -)"
refs_on_disk="$(cd "$SRC_SKILL/references" && ls *.md | sort | paste -sd' ' -)"
refs_in_runner="$(sed -n 's/^SKILL_REFERENCE_FILES="\(.*\)"$/\1/p' "$SRC_SKILL/scripts/feature-run.sh" | tr ' ' '\n' | sort | paste -sd' ' -)"
[ -n "$refs_in_skill" ] && [ "$refs_in_skill" = "$refs_on_disk" ] && [ "$refs_in_skill" = "$refs_in_runner" ] \
  || fail "참조 문서 목록 불일치 — SKILL.md 언급($refs_in_skill) / references/ 파일($refs_on_disk) / 러너 목록($refs_in_runner)"
for ref in $refs_in_skill; do cmp -s "$SRC_SKILL/references/$ref" "$INSTALLED/references/$ref" || fail "A1: 참조 문서 누락/불일치: references/$ref"; done
cmp -s "$SRC_SKILL/templates/feature-contract.toon" "$INSTALLED/templates/feature-contract.toon" && cmp -s "$SOURCE_ROOT/.claude/skills/feature-patch/SKILL.md" "$INSTALLED/templates/feature-patch/SKILL.md" \
  && [ -f "$INSTALLED/templates/feature-patch.html" ] && [ -f "$INSTALLED/schemas/worker-result.schema.json" ] || fail "A1: 계약 초안 템플릿·feature-patch 문서·스키마 누락/불일치"
for runtime_file in feature-contract feature-codex-app-server feature-watch runtime-manifest.json; do
  cmp -s "$FEATURE_SMOKE_RUNTIME_DIR/$runtime_file" "$INSTALLED/bin/$runtime_file" || fail "A1: Rust 런타임 파일 누락/불일치: bin/$runtime_file"
done
echo "[OK] A1. 첫 설치 — main 의 커밋만(미커밋 변경 제외)·소스 기록·공용 진입 문서·참조 문서 전부, 빌드·모델 호출 0회"

# ---------- A2. 프로젝트를 주면 초기화까지 — 프로젝트에는 런타임 사본이 없다 ----------
PROJECT="$SCRATCH/project"; git init -q "$PROJECT"
install_from "$MAIN" "$PROJECT"
[ "$RC" = 0 ] && [ -f "$PROJECT/.claude/feature/config.sh" ] && [ -x "$PROJECT/.claude/hooks/feature_native_agent.sh" ] && [ -x "$PROJECT/.claude/hooks/feature_watch_question.sh" ] && [ -x "$PROJECT/.codex/hooks/worker_guard.sh" ] \
  || fail "A2: 프로젝트가 초기화되지 않음(rc $RC): $(cat "$OUT")"
[ "$(cd "$PROJECT" && find . -path ./.git -prune -o \( -name 'SKILL.md' -o -name 'feature-run.sh' -o -name 'feature-contract' -o -name 'feature-live' -o -path '*/scripts/lib' \) -print)" = "" ] || fail "A2: 프로젝트에 런타임 사본이 있음"
grep -q 'TEST_CMD LINT_CMD' "$OUT" || fail "A2: 채울 설정을 알리지 않음"
jq -e '. as $settings | ([.hooks.PostToolUse[] | select(.matcher!="AskUserQuestion")]) as $old_post | (.hooks.PostToolUse | length) == 6 and (($old_post[0:4]) | map(.matcher) == ["Agent", "SendMessage", "Agent", "SendMessage"])
  and ($old_post[4] == {matcher: "Bash", hooks: [{type: "command", command: "$CLAUDE_PROJECT_DIR/.claude/skills/feature/scripts/hooks/tool-output.sh"}]})
  and (([.hooks.PostToolUse[] | select(.matcher=="AskUserQuestion")] | .[0]) == {matcher: "AskUserQuestion", hooks: [{type: "command", command: "$CLAUDE_PROJECT_DIR/.claude/hooks/feature_watch_question.sh"}]})
  and (all("PreToolUse", "PostToolUseFailure"; . as $event | any($settings.hooks[$event][]; .matcher=="AskUserQuestion" and any(.hooks[]; .command=="$CLAUDE_PROJECT_DIR/.claude/hooks/feature_watch_question.sh"))))
  and (all("Stop", "SessionEnd"; . as $event | any($settings.hooks[$event][]; any(.hooks[]; .command=="$CLAUDE_PROJECT_DIR/.claude/hooks/feature_watch_question.sh"))))
  and ([.hooks.SessionStart[] | select(.matcher == "compact") | .hooks[].command] == ["$CLAUDE_PROJECT_DIR/.claude/hooks/compact_recovery.sh"])
  and ([.hooks.PreCompact[] | select(has("matcher") | not) | .hooks[].command] == ["$CLAUDE_PROJECT_DIR/.claude/skills/feature/scripts/hooks/precompact.sh"])' \
  "$PROJECT/.claude/settings.json" >/dev/null || fail "A2: settings.json 의 훅 등록이 다름"
( source "$SRC_SKILL/scripts/lib/config-layout.sh"; feature_config_runtime_lines "$PROJECT/.claude/feature/config.sh" >/dev/null ) || fail "A2: 설정 템플릿이 설정 전용 판정을 통과하지 못함"
for v in FAST_CHECK_CMD UNIT_CHECK_CMD RISK_VERIFY_CMD CONTRACT_PREFLIGHT_CMD TEST_POLICY_PATHS LINT_POLICY_PATHS FAST_CHECK_POLICY_PATHS RISK_VERIFY_POLICY_PATHS; do
  grep -q "^$v=\"\"\$" "$PROJECT/.claude/feature/config.sh" || fail "A2: 설정 템플릿에 $v 기본값(빈 값 = 미설정)이 없음"
done
echo "[OK] A2. install.sh <프로젝트> — 초기화·훅 등록·설정 템플릿, 런타임 사본 없음"

# ---------- A3. 반복 설치 — 빌드 0회, 저장소·진입 문서·프로젝트의 내용과 시각 불변. 사용자 설정은 그대로 ----------
sed -i.sedbak 's/^TEST_CMD=.*/TEST_CMD="npm test"/' "$PROJECT/.claude/feature/config.sh" && rm -f "$PROJECT/.claude/feature/config.sh.sedbak"
printf '# 프로젝트 커스텀 규칙\n' >> "$PROJECT/.claude/hooks/core_rules.md"
before="$(state_of "$STORE" "$HOME" "$PROJECT")"
install_from "$MAIN" "$PROJECT"
[ "$RC" = 0 ] && [ "$(state_of "$STORE" "$HOME" "$PROJECT")" = "$before" ] && [ ! -s "$CALLS" ] && ! grep -q WARN "$OUT" || fail "A3: 반복 설치가 무언가를 바꾸거나 빌드하거나 경고함(rc $RC): $(cat "$CALLS" "$OUT")"
echo "[OK] A3. 반복 설치 — 빌드 0회, 저장소·홈·프로젝트의 내용과 시각 불변"

# ---------- A4. 실제 cargo 빌드 — 스테이징에서 cargo build --locked --release, 같은 검증 ----------
(cd "$SOURCE_ROOT" && git ls-files -z -co --exclude-standard -- rust | xargs -0 tar -cf - ) | tar -xf - -C "$MAIN"
git -C "$MAIN" checkout -q -- .claude && rm -f "$MAIN/.claude/skills/feature/scripts/uncommitted.sh"
_shared_layout_commit "$MAIN" with-rust "2026-01-04T00:00:00+00:00"
PATH="$OUTER_PATH" command -v cargo >/dev/null 2>&1 || fail "A4: cargo 없음 — 실제 빌드 경로 사례에는 Rust toolchain 이 PATH 에 필요하다"
PATH="$OUTER_PATH" install_from "$MAIN"
VERSION_R="$(version_of "$MAIN" main)"
[ "$RC" = 0 ] && [ "$(default_version)" = "$VERSION_R" ] && (release_verify "$STORE/versions/$VERSION_R") || fail "A4: cargo 빌드 설치 실패(rc $RC): $(tail -20 "$OUT")"
jq -e --arg lock "$(grep -A3 '^name = "toon-format"$' "$SOURCE_ROOT/rust/Cargo.lock" | sed -n 's/^checksum = "\(.*\)"$/\1/p')" \
  '.codec.crate == "toon-format" and .codec.version == "0.7.0" and .codec.license == "MIT" and .codec.checksum == $lock and (.rustc | startswith("rustc 1"))' \
  "$STORE/versions/$VERSION_R/bin/runtime-manifest.json" >/dev/null || fail "A4: cargo 빌드 manifest 의 codec·rustc 기록 불일치: $(cat "$STORE/versions/$VERSION_R/bin/runtime-manifest.json")"
[ "$("$STORE/versions/$VERSION_R/bin/feature-contract" version | jq -r .toon)" = 4.4.0 ] || fail "A4: 빌드한 계약 명령의 version 이 toon 4.4.0 을 내지 않음"
echo "[OK] A4. 실제 cargo 빌드로 설치한 버전이 검증을 통과한다"

# ---------- A5. 실패 — 원인을 말하고, 설치된 버전·기본 버전·진입 문서·프로젝트는 그대로, 다음 단계는 실행하지 않는다 ----------
FRESH="$SCRATCH/fresh"; git init -q "$FRESH"
mkdir -p "$PROJECT/.agent-work/reviews" && printf 'in-progress\n' > "$PROJECT/.agent-work/reviews/keep.txt"
before="$(state_of "$STORE" "$HOME" "$PROJECT" "$FRESH")"
install_expect_fail() { # 라벨 기대-문구 checkout args…
  local label="$1" want="$2"; shift 2
  install_from "$@"
  [ "$RC" = 1 ] && grep -qF -- "$want" "$OUT" || fail "A5($label): '$want' 를 말하며 exit 1 이 아님(rc $RC): $(cat "$OUT")"
  ! grep -q '^\[OK\] \(설치\|기본 버전\|프로젝트 준비\)' "$OUT" || fail "A5($label): 실패했는데 성공 문구를 냄: $(cat "$OUT")"
  [ "$(state_of "$STORE" "$HOME" "$PROJECT" "$FRESH")" = "$before" ] && [ -z "$(ls -A "$STORE/staging")" ] && [ ! -e "$STORE/lock" ] || fail "A5($label): 실패했는데 저장소·홈·프로젝트가 바뀌었거나 스테이징·잠금이 남음"
}
main_commit() { _shared_layout_commit "$MAIN" "$1" "2026-01-05T00:00:00+00:00"; } # tag — 작업 트리를 main 의 새 커밋으로
echo "새 커밋" >> "$MAIN/.claude/skills/feature/references/pitfalls.md"; main_commit next-version
# cargo 없는 PATH: cargo 가 든 디렉터리는 cargo 만 뺀 링크 디렉터리로 바꾼다(git·jq 등은 그대로 찾는다)
NO_CARGO="$SCRATCH/no-cargo-bin"; mkdir -p "$NO_CARGO"; no_cargo_path="$NO_CARGO"
IFS=: read -r -a path_dirs <<< "$PATH"
for path_dir in "${path_dirs[@]}"; do
  if [ -e "$path_dir/cargo" ]; then
    for tool in "$path_dir"/*; do [ "${tool##*/}" = cargo ] || ln -sf "$tool" "$NO_CARGO/${tool##*/}"; done
  else no_cargo_path="$no_cargo_path:$path_dir"; fi
done
PATH="$no_cargo_path" install_expect_fail "cargo 없음" "build: cargo 없음" "$MAIN" "$FRESH"
FAKE_CARGO_FAIL=1 install_expect_fail "빌드 실패" "build: cargo build --locked --release 실패" "$MAIN" "$FRESH"
case "$(uname -m)" in arm64|aarch64) other_host=x86_64-unknown-linux-gnu;; *) other_host=aarch64-apple-darwin;; esac
FAKE_RUSTC_HOST="$other_host" install_expect_fail "다른 OS/arch 의 빌드" "RUNTIME_ARTIFACT_INVALID: target:" "$MAIN" "$FRESH"
BAD_BINARY="$SCRATCH/bad-binary"; mkdir -p "$BAD_BINARY" && cp -p "$FEATURE_SMOKE_RUNTIME_DIR"/* "$BAD_BINARY/"
printf 'X' | dd of="$BAD_BINARY/feature-contract" bs=1 seek=100 conv=notrunc 2>/dev/null
install_expect_fail "바뀐 바이너리" "RUNTIME_ARTIFACT_INVALID: sha256:" "$MAIN" --runtime-dir "$BAD_BINARY" "$FRESH"
BAD_MANIFEST="$SCRATCH/bad-manifest"; mkdir -p "$BAD_MANIFEST" && cp -p "$FEATURE_SMOKE_RUNTIME_DIR"/* "$BAD_MANIFEST/"
jq '.abi = 2' "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json" > "$BAD_MANIFEST/runtime-manifest.json"
install_expect_fail "바뀐 manifest" "RUNTIME_ARTIFACT_INVALID: abi:" "$MAIN" --runtime-dir "$BAD_MANIFEST" "$FRESH"
# 불완전한 커밋: 참조 문서가 없거나 비었거나, 항목(schemas/)이 없다
SKILL="$MAIN/.claude/skills/feature"
mv "$SKILL/references/exit-states-resume.md" "$SCRATCH/held-reference"; main_commit no-reference
install_expect_fail "참조 문서 누락" "references/exit-states-resume.md" "$MAIN" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" "$FRESH"
mv "$SCRATCH/held-reference" "$SKILL/references/exit-states-resume.md"; cp "$SKILL/references/impl-docs.md" "$SCRATCH/held-reference"; : > "$SKILL/references/impl-docs.md"; main_commit empty-reference
install_expect_fail "빈 참조 문서" "references/impl-docs.md" "$MAIN" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" "$FRESH"
cp "$SCRATCH/held-reference" "$SKILL/references/impl-docs.md"; mv "$SKILL/schemas" "$SCRATCH/held-schemas"; main_commit no-schemas
install_expect_fail "항목 누락" "schemas" "$MAIN" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" "$FRESH"
mv "$SCRATCH/held-schemas" "$SKILL/schemas"; main_commit repaired
# 잘못된 인자·대상은 설치를 시작하기 전에 거부한다
mkdir -p "$SCRATCH/no-git"
install_expect_fail "모르는 옵션" "알 수 없는 옵션: --bogus" "$MAIN" --bogus "$FRESH"
install_expect_fail "--allow-inflight" "--allow-inflight 는 없어졌다 — 설치와 업데이트는 실행 중인 피처가 쓰는 버전을 바꾸지 않으므로" "$MAIN" --allow-inflight "$FRESH"
install_expect_fail "프로젝트 둘" "프로젝트는 하나만 받는다" "$MAIN" "$FRESH" "$PROJECT"
install_expect_fail "없는 프로젝트" "프로젝트 디렉터리가 없다" "$MAIN" "$SCRATCH/no-such-project"
install_expect_fail "git 이 아닌 프로젝트" "프로젝트가 git 저장소가 아니다" "$MAIN" "$SCRATCH/no-git"
install_expect_fail "없는 런타임 디렉터리" "--runtime-dir 뒤에 런타임 디렉터리가 필요하다" "$MAIN" --runtime-dir "$SCRATCH/no-such-runtime"
install_from "$MAIN" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" "$MAIN"
[ "$RC" = 1 ] && grep -q '소스 저장소다' "$OUT" && [ -z "$(git -C "$MAIN" status --porcelain)" ] || fail "A5: 소스 저장소를 프로젝트로 받았거나 바꿈(rc $RC): $(cat "$OUT")"
echo "[OK] A5. cargo 없음·빌드 실패·다른 arch·바뀐 런타임·불완전한 커밋·잘못된 인자 → 원인 안내, 저장소·홈·프로젝트 무손상"

# ---------- A6. 소스 저장소 기록 — 이미 기록된 저장소를 쓴다. 빈 저장소(store)면 이 체크아웃을 적는다. 지원하지 않는 main 은 거부 ----------
OTHER="$SCRATCH/other-source"; git clone -q "$MAIN" "$OTHER"
echo "다른 저장소의 커밋" >> "$OTHER/.claude/skills/feature/references/pitfalls.md"; _shared_layout_commit "$OTHER" other "2026-01-06T00:00:00+00:00"
echo "기록된 저장소의 새 커밋" >> "$SKILL/references/pitfalls.md"; main_commit recorded
install_from "$OTHER" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR"
[ "$RC" = 0 ] && [ "$(jq -r .source "$STORE/source.json")" = "$MAIN" ] && [ "$(default_version)" = "$(version_of "$MAIN" main)" ] && [ ! -e "$STORE/versions/$(version_of "$OTHER" main)" ] \
  || fail "A6: 다른 체크아웃의 install.sh 가 기록된 소스 저장소의 main 을 설치하지 않음(rc $RC): $(cat "$OUT")"
(export FEATURE_SKILL_HOME="$SCRATCH/second-store" CLAUDE_CONFIG_DIR="$SCRATCH/second-config"; install_from "$OTHER" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR"; [ "$RC" = 0 ]) \
  && [ "$(jq -r .source "$SCRATCH/second-store/source.json")" = "$OTHER" ] && [ "$(readlink "$SCRATCH/second-store/current")" = "versions/$(version_of "$OTHER" main)" ] \
  || fail "A6: 빈 저장소에서 이 체크아웃을 소스로 적고 설치하지 않음: $(cat "$OUT")"
git -C "$OTHER" checkout -q --detach && git -C "$OTHER" branch -f main unsupported
(export FEATURE_SKILL_HOME="$SCRATCH/third-store"; install_from "$OTHER" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" "$FRESH"; [ "$RC" = 1 ]) \
  && grep -q RUNTIME_REF_UNSUPPORTED "$OUT" && [ ! -L "$SCRATCH/third-store/current" ] && [ -z "$(ls -A "$SCRATCH/third-store/versions")" ] && [ "$(ls -A "$FRESH")" = .git ] \
  || fail "A6: 공용 배치를 지원하지 않는 커밋을 거부하지 않았거나 프로젝트를 초기화함: $(cat "$OUT")"
shared_layout_remove "$SCRATCH/second-store" "$SCRATCH/third-store"
echo "[OK] A6. 기록된 소스 저장소의 main 을 설치하고 기록을 유지한다 / 빈 저장소면 이 체크아웃을 적는다 / 지원하지 않는 main 은 RUNTIME_REF_UNSUPPORTED"

# ---------- A7. 사용자 스킬 디렉터리의 남의 항목 — 그대로 두고 알린다. --replace-entry 는 백업으로 옮긴다 ----------
ENTRY_DIR="$CLAUDE_CONFIG_DIR/skills/feature"; mv "$ENTRY_DIR" "$SCRATCH/held-entry"; mkdir "$ENTRY_DIR"; echo '내 스킬' > "$ENTRY_DIR/SKILL.md"
install_from "$MAIN"
[ "$RC" = 0 ] && [ "$(cat "$ENTRY_DIR/SKILL.md")" = '내 스킬' ] && grep -q '/feature 은 아직 공용 런타임을 쓰지 않는다' "$OUT" || fail "A7: 남의 진입 항목을 바꿨거나 알리지 않음(rc $RC): $(cat "$OUT")"
install_from "$MAIN" --replace-entry
[ "$RC" = 0 ] && cmp -s "$ENTRY_DIR/SKILL.md" "$SCRATCH/held-entry/SKILL.md" && grep -rqx '내 스킬' "$CLAUDE_CONFIG_DIR/feature-skill-backup" || fail "A7: --replace-entry 가 백업·교체하지 않음(rc $RC): $(cat "$OUT")"
echo "[OK] A7. 남의 진입 항목 보존·안내 / --replace-entry 백업"

# ---------- B1. 훅 등록 검사 — 이벤트·실제 command·matcher 마다. 있는 settings.json 은 고치지 않고 추가할 항목을 출력한다 ----------
TEMPLATE_SETTINGS="$SOURCE_ROOT/.claude/settings.json"
REG_COUNT=0
registered_as() { # jq 식 — 템플릿을 그 식으로 바꾼 settings.json 을 가진 새 프로젝트의 init. 출력 $OUT, 파일 불변을 확인한다
  REG_COUNT=$((REG_COUNT + 1)); REG="$SCRATCH/registration-$REG_COUNT"
  git init -q "$REG"; mkdir -p "$REG/.claude"; jq "$1" "$TEMPLATE_SETTINGS" > "$REG/.claude/settings.json"; cp "$REG/.claude/settings.json" "$SCRATCH/settings.before"
  init_at "$REG"
  [ "$RC" = 0 ] || fail "B1($1): init 실패(rc $RC): $(cat "$OUT")"
  cmp -s "$REG/.claude/settings.json" "$SCRATCH/settings.before" || fail "B1($1): 기존 settings.json 을 수정함"
}
missing_count() { grep -c '^  - \[WARN\] .*settings.json 의 ' "$OUT" || true; }
registered_as '.'; [ "$(missing_count)" = 0 ] || fail "B1: 등록이 완전한데 경고함: $(cat "$OUT")"
registered_as '{hooks: {UserPromptSubmit: [{hooks: [{type: "command", command: "$CLAUDE_PROJECT_DIR/.claude/hooks/pre_bash_guard.sh"}]}]}}'
grep -q 'PreToolUse 에 pre_bash_guard.sh 미등록' "$OUT" || fail "B1: 잘못된 이벤트 등록을 등록으로 봄"
registered_as '.hooks.PreToolUse |= map(.hooks |= map(if (.command // "") | endswith("/pre_bash_guard.sh") then .command = "echo disabled pre_bash_guard.sh" else . end))'
grep -q 'PreToolUse 에 pre_bash_guard.sh 미등록' "$OUT" && [ "$(missing_count)" = 1 ] || fail "B1: 비활성 문자열(echo disabled ...)을 등록으로 봄"
registered_as '.hooks.UserPromptSubmit[0].hooks[0].command = "$CLAUDE_PROJECT_DIR/.claude/hooks/inject_core_rules.sh"'
grep -q '레거시 inject_core_rules.sh' "$OUT" && grep -q 'inject_conventions.sh로 교체' "$OUT" || fail "B1: 레거시 core rules 주입 훅의 교체 안내 누락"
registered_as 'del(.hooks.SessionStart)'
grep -q 'SessionStart 에 compact_recovery.sh 미등록' "$OUT" && grep -q '"matcher": "compact"' "$OUT" && ! grep -q 'UserPromptSubmit 에\|PreToolUse 에' "$OUT" || fail "B1: SessionStart 미등록의 항목이 없거나 등록된 다른 훅까지 알림"
# command 는 같지만 matcher 가 compact 가 아니거나 없으면 의도한 등록이 아니다. compact 를 포함한 대안 목록은 등록이다
for change in '.hooks.SessionStart[0].matcher = "startup"' 'del(.hooks.SessionStart[0].matcher)'; do
  registered_as "$change"
  grep -q 'SessionStart 에 compact_recovery.sh 가 있지만 matcher "compact" 로 실행되는 항목이 없습니다' "$OUT" && grep -q '"matcher": "compact"' "$OUT" && [ "$(missing_count)" = 1 ] || fail "B1($change): 잘못된 matcher 를 정상으로 판정함"
done
registered_as '.hooks.SessionStart[0].matcher = "resume|compact"'; [ "$(missing_count)" = 0 ] || fail "B1: compact 를 포함한 matcher 인데 경고함"
registered_as '.hooks.PreToolUse |= map(select(.matcher != "SubagentHandback"))'
grep -q 'PreToolUse 에 feature_native_agent.sh 가 있지만 matcher "SubagentHandback" 로 실행되는 항목이 없습니다' "$OUT" && grep -q '"matcher": "SubagentHandback"' "$OUT" && [ "$(missing_count)" = 1 ] || fail "B1: matcher 별 항목 하나의 누락을 정확히 알리지 않음"
registered_as 'del(.hooks.PreCompact)'
grep -q 'PreCompact 에 precompact.sh 미등록' "$OUT" && grep -qF '"command": "$CLAUDE_PROJECT_DIR/.claude/skills/feature/scripts/hooks/precompact.sh"' "$OUT" && [ "$(missing_count)" = 1 ] || fail "B1: PreCompact 미등록을 정확히 알리지 않음"
registered_as '.hooks.PostToolUse |= map(select(.matcher != "Bash"))'
grep -q 'PostToolUse 에 tool-output.sh 미등록' "$OUT" && grep -qF '"matcher": "Bash"' "$OUT" && [ "$(missing_count)" = 1 ] || fail "B1: tool-output 미등록을 정확히 알리지 않음"
# 깨우기·알림 훅은 러너의 dispatch 전 검사(native-wake-budget.sh)와 같은 판정이다 — 기본 대기 예산 + 여유(11250초), 세션이 읽는 설정 파일 전부, timeout 의 타입까지
wake_warned() { # 문구 — 경고 한 줄에 문구가 있고 배포 항목(43200)을 보여 준다
  grep -q '깨우기 훅 등록이 러너의 dispatch 전 검사를 통과하지 못합니다' "$OUT" && grep -qF -- "$1" "$OUT" && [ "$(grep -c '"timeout": 43200' "$OUT")" = 2 ] && [ "$(missing_count)" = 1 ]
}
registered_as '(.hooks.PostToolUse[].hooks[] | select(.command | endswith("feature_native_wake.sh"))) |= del(.async, .asyncRewake)'
wake_warned 'async·asyncRewake 가 둘 다 true 가 아니다' && grep -q '"asyncRewake": true' "$OUT" || fail "B1: 동기로 등록된 깨우기 훅을 정상으로 판정함: $(cat "$OUT")"
for change in '(.hooks.PostToolUse[].hooks[] | select(.command | endswith("feature_native_wake.sh"))).timeout = 4200' \
  '(.hooks.PostToolUse[] | select(.matcher == "SendMessage") | .hooks[] | select(.command | endswith("feature_native_wake.sh"))).timeout = 4200'; do
  registered_as "$change"
  wake_warned 'timeout 4200 이 필요한 11250 보다 짧다' || fail "B1($change): 대기 예산보다 짧은 깨우기 훅 timeout 을 알리지 않음: $(cat "$OUT")"
done
registered_as '(.hooks.PostToolUse[].hooks[] | select(.command | endswith("feature_native_wake.sh"))).timeout = "43200"'
wake_warned 'timeout 이 양수가 아니다' || fail "B1: 문자열 timeout 을 정상으로 판정함(러너는 거부한다): $(cat "$OUT")"
# 이 세션이 함께 읽는 settings.local.json 의 짧은 등록도 러너처럼 본다 — settings.json 은 그대로다
REG_COUNT=$((REG_COUNT + 1)); REG="$SCRATCH/registration-$REG_COUNT"; git init -q "$REG"; mkdir -p "$REG/.claude"; cp "$TEMPLATE_SETTINGS" "$REG/.claude/settings.json"
jq '{hooks: {PostToolUse: [.hooks.PostToolUse[] | select(any(.hooks[]; .command | endswith("feature_native_wake.sh"))) | .hooks |= map(.timeout = 4200)]}}' "$TEMPLATE_SETTINGS" > "$REG/.claude/settings.local.json"
init_at "$REG"
[ "$RC" = 0 ] && wake_warned "/.claude/settings.local.json matcher" && cmp -s "$REG/.claude/settings.json" "$TEMPLATE_SETTINGS" \
  || fail "B1: settings.local.json 의 짧은 깨우기 훅 timeout 을 알리지 않음(rc $RC): $(cat "$OUT")"
echo "[OK] B1. 훅 등록 — 이벤트·command·matcher·async 마다 판정, 추가할 항목 출력, settings.json 불변"

# ---------- B2. native Agent 정의 — backend 는 로더가 읽은 값으로 판정(설정 표기 무관)·프로젝트 루트에서 실행·호출 쪽 경로/세션 변수 격리 ----------
# init 은 다른 프로젝트의 Claude Code 세션에서 실행되기도 한다 — 그 세션의 경로 변수·CLAUDE_PID 가 대상 프로젝트의 판정에 섞이면 안 된다.
expected_defs="$(for m in DESIGN_REVISION_MODEL VALIDATOR_MODEL WORKER_MODEL REVIEWER_MODEL FIXER_MODEL; do sed -n "s/^$m=\"\([^\"]*\)\".*/\1/p" "$SRC_TEMPLATE"; done | grep -c '^claude' || true)"
[ "$expected_defs" -gt 0 ] || fail "B2: 소스 템플릿에 claude 모델 역할이 없어 검사할 수 없음"
defs_count() { find "$1/.claude/agents" -maxdepth 1 -name 'feature-*.md' 2>/dev/null | wc -l | tr -d ' '; }
BACKEND_COUNT=0
init_with_backend_line() { # line(빈 값 = 줄 없음)
  BACKEND_COUNT=$((BACKEND_COUNT + 1)); DEFS="$SCRATCH/backend-$BACKEND_COUNT"; git init -q "$DEFS"; mkdir -p "$DEFS/.claude/feature"
  if [ -n "$1" ]; then awk -v l="$1" '/^CLAUDE_BACKEND=/{print l; next} {print}' "$SRC_TEMPLATE" > "$DEFS/.claude/feature/config.sh"
  else grep -v '^CLAUDE_BACKEND=' "$SRC_TEMPLATE" > "$DEFS/.claude/feature/config.sh"; fi
  printf 'native\n' > "$DEFS/.smoke-native-backend"
  init_at "$DEFS"
  [ "$RC" = 0 ] && ! grep -q 'effective CLAUDE_BACKEND' "$OUT" || fail "B2: [$1] init 실패 또는 내부 줄 노출(rc $RC): $(cat "$OUT")"
}
for backend_line in "CLAUDE_BACKEND='native'" 'CLAUDE_BACKEND="${SMOKE_NATIVE_BACKEND:-native}"' 'export CLAUDE_BACKEND=native' 'CLAUDE_BACKEND=native   # 주석' '' \
    'CLAUDE_BACKEND="$(cat .smoke-native-backend 2>/dev/null || echo legacy_cli)"'; do
  init_with_backend_line "$backend_line"
  [ "$(defs_count "$DEFS")" = "$expected_defs" ] || fail "B2: [$backend_line] 에서 native Agent 정의 ${expected_defs}개를 만들지 않음: $(cat "$OUT")"
done
init_with_backend_line 'CLAUDE_BACKEND="legacy_cli"'
[ "$(defs_count "$DEFS")" = 0 ] && grep -q 'native 로 라우팅되는 역할이 없다 — 아무것도 쓰지 않았다' "$OUT" || fail "B2: legacy_cli 에서 정의를 썼거나 판정 결과를 알리지 않음: $(cat "$OUT")"
DECOY="$SCRATCH/decoy-project"; git init -q "$DECOY"; mkdir -p "$DECOY/.claude/agents"; DEFS="$SCRATCH/backend-decoy"; git init -q "$DEFS"
RC=0; (cd "$DECOY" && export FEATURE_PROJECT_ROOT="$DECOY" FEATURE_ORIGIN_ROOT="$DECOY" FEATURE_NATIVE_AGENTS_DIR="$DECOY/.claude/agents" CLAUDE_PID="$$" CLAUDE_PROJECT_DIR="$DECOY" \
  && shared_layout_manage "$STORE/bin/feature-skill" init "$DEFS") > "$OUT" 2>&1 || RC=$?
[ "$RC" = 0 ] && [ "$(defs_count "$DEFS")" = "$expected_defs" ] && [ "$(defs_count "$DECOY")" = 0 ] || fail "B2: 호출 쪽 경로 변수를 따라 다른 프로젝트에 정의를 썼거나 대상에 쓰지 않음(rc $RC): $(cat "$OUT")"
! grep -q '이 명령을 실행한 Claude Code 세션' "$OUT" && grep -q '\[ACTION\] 이 프로젝트에서 이미 열려 있는 Claude Code 세션은' "$OUT" || fail "B2: init 을 부른 다른 세션의 재시작 판정이 섞였거나 재시작 안내가 없음: $(cat "$OUT")"
! grep -q '^\(claude\|codex\) ' "$CALLS" || fail "B2: 설치·초기화가 모델 CLI 를 부름: $(cat "$CALLS")"
echo "[OK] B2. native Agent 정의 — 설정 표기 5종·cwd 상대 설정은 같은 판정, legacy_cli 는 무기록, 호출 쪽 경로 변수·CLAUDE_PID 격리"

# 아래부터는 런타임 자체의 검사다 — 프로젝트 사본에서 돈다. 설치 사례의 홈·저장소·가짜 도구를 쓰지 않는다
export HOME="$OUTER_HOME" PATH="$OUTER_PATH"; unset XDG_DATA_HOME CLAUDE_CONFIG_DIR CALLS
if [ -n "$OUTER_STORE" ]; then export FEATURE_SKILL_HOME="$OUTER_STORE"; else unset FEATURE_SKILL_HOME; fi

# ---------- 3. 프로젝트 사본 — 사용자 설정의 로드·러너 시작·템플릿 계약·설정 가드 ----------
embedded_install "$TARGET"
sed -i.sedbak 's/^TEST_CMD=.*/TEST_CMD="npm test"/' "$TARGET_SKILL/config.sh" && rm -f "$TARGET_SKILL/config.sh.sedbak"
printf '# 프로젝트 커스텀 규칙\n' >> "$TARGET/.claude/hooks/core_rules.md"
# 기본 설정: 워커 스킬 주입 없음, backend 는 native/app_server (CHANGE_ME 가드를 지나려면 값을 채운 스킬 사본의 로더를 쓴다)
NEW_COPY_LOADER="$(filled_skill_copy "$SRC_SKILL" "$SCRATCH/new-install-copy/feature")"
worker_rules="$(FEATURE_PROJECT_ROOT="$TARGET" bash -c 'source "$1"; load_worker_rules' _ "$NEW_COPY_LOADER")" || fail "기본 설정: load_worker_rules 실패"
grep -q '\[WORKER SKILL:' <<< "$worker_rules" && fail "기본 설정에서 워커 스킬이 주입됨 (WORKER_SKILLS 는 비어 있어야 함)"
new_backends="$(FEATURE_PROJECT_ROOT="$TARGET" bash -c 'source "$1"; printf "%s|%s" "$(role_backend WORKER)" "$(role_backend VALIDATOR)"' _ "$NEW_COPY_LOADER")"
[ "$new_backends" = "claude_native|codex_app_server" ] || fail "기본 backend 가 native/app_server 가 아님 ($new_backends)"
# 러너가 요구하는 런타임 계약 표식과 런타임 모듈의 표식이 같다(스크립트만 섞인 사본은 러너가 거부한다)
[ "$(sed -n 's/^REQUIRED_RUNTIME_CONTRACT_VERSION=//p' "$TARGET_SKILL/scripts/feature-run.sh")" = "$(sed -n 's/^FEATURE_RUNTIME_CONTRACT_VERSION=//p' "$SOURCE_RUNTIME_LIB")" ] \
  || fail "혼합 버전: feature-run.sh 가 요구하는 런타임 계약 표식이 scripts/lib/runtime.sh 와 다름"
# 선택 설정 줄이 하나도 없는 config.sh 로 러너가 시작해 첫 반환(DESIGN_MISSING)까지 간다
cp "$TARGET_SKILL/config.sh" "$SCRATCH/config.full"
grep -v '^FAST_CHECK_\|^UNIT_CHECK_\|^RISK_VERIFY_\|_POLICY_PATHS=\|^CONTRACT_PREFLIGHT_' "$SCRATCH/config.full" | sed 's/^LINT_CMD=.*/LINT_CMD="true"/' > "$TARGET_SKILL/config.sh"
OLD_CONFIG_TARGET="$SCRATCH/old-config-run"; mkdir -p "$OLD_CONFIG_TARGET" && cp -R "$TARGET/.claude" "$OLD_CONFIG_TARGET/.claude"
# 설정 파일의 실행 경로가 환경 변수보다 우선한다. CLI가 설치되지 않은 러너에서도 같은 사전 검사를 거친다.
config_fixture_set "$OLD_CONFIG_TARGET/.claude/skills/feature/config.sh" CLAUDE_BIN "$TOOLS/claude" CODEX_BIN "$TOOLS/codex"
printf '.agent-work/\n' > "$OLD_CONFIG_TARGET/.gitignore"
(cd "$OLD_CONFIG_TARGET" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.com commit -qm init)
old_config_rc=0
(cd "$OLD_CONFIG_TARGET" && env -u CLAUDE_PID CALLS="$SCRATCH/old-config.calls" bash .claude/skills/feature/scripts/feature-run.sh) > "$SCRATCH/old-config-run.log" 2>&1 || old_config_rc=$?
[ "$old_config_rc" = 3 ] && grep -q 'DESIGN_MISSING' "$SCRATCH/old-config-run.log" \
  || fail "선택 설정 줄이 없는 config 로 러너가 시작하지 못함(rc $old_config_rc): $(tail -20 "$SCRATCH/old-config-run.log")"
[ ! -s "$SCRATCH/old-config.calls" ] || fail "설계 문서가 없는데 모델 CLI를 호출함"
# 설치된 템플릿은 feature_id 만 맞추면 설치된 검사기가 새 피처의 구현 계약(버전 2)으로 받는다. 그대로 내면 ID_FEATURE_MISMATCH 다
TPL_WT="$SCRATCH/template-wt"; mkdir -p "$TPL_WT/docs" "$TPL_WT/src/orders"
printf 'spec\n' > "$TPL_WT/docs/order-spec.md"; seq 10 > "$TPL_WT/src/orders/service.js"; seq 6 > "$TPL_WT/src/orders/repository.js"
echo 'Orders over the credit limit must be rejected.' > "$SCRATCH/template-request.txt"
printf '%s\n' '{"type":"USER_DECISION","id":"UD-001","scope":"design","question":"q","answer":"a","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}' \
  '{"type":"USER_DECISION","id":"UD-002","scope":"impl","question":"q","answer":"a","link":{"kind":"WORKER_GAP","key":"01-credit-check#1"},"source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}' > "$SCRATCH/template-journal.jsonl"
"$TARGET_SKILL/bin/feature-contract" decode "$TARGET_SKILL/templates/feature-contract.toon" > "$SCRATCH/template-raw.json" || fail "설치된 템플릿 decode 실패"
jq '.feature_id = "install-smoke"' "$SCRATCH/template-raw.json" > "$SCRATCH/template-own.json"
template_check() { # contract.json
  "$TARGET_SKILL/bin/feature-contract" check --stage IMPL --feature-id install-smoke --worktree "$TPL_WT" --journal "$SCRATCH/template-journal.jsonl" \
    --request-txt "$SCRATCH/template-request.txt" --before - "$1" > "$SCRATCH/template.out"
}
[ "$(jq .schema_version "$SCRATCH/template-own.json")" = 2 ] && template_check "$SCRATCH/template-own.json" \
  || fail "설치된 템플릿을 설치된 검사기가 받지 않음: $(cat "$SCRATCH/template.out")"
! template_check "$SCRATCH/template-raw.json" && grep -q ID_FEATURE_MISMATCH "$SCRATCH/template.out" \
  || fail "템플릿의 feature_id 를 그대로 내도 거부되지 않음: $(cat "$SCRATCH/template.out")"
# 덜 채운 설정 전용 config: 로더의 가드가 사용 시점에 거부한다. set -u 진입점(러너)처럼 source 해도 셸의 unbound variable 이 아니라 로더의 [FAIL] 이다
printf 'TEST_CMD="npm test"\nLINT_CMD="true"\n' > "$TARGET_SKILL/config.sh"
for options in "" "set -euo pipefail;"; do
  partial_rc=0; bash -c "$options"' source "$1"' _ "$TARGET_LOADER" > "$SCRATCH/partial-load.log" 2>&1 || partial_rc=$?
  [ "$partial_rc" = 1 ] && grep -q '비워둘 수 없습니다' "$SCRATCH/partial-load.log" && ! grep -q 'unbound variable' "$SCRATCH/partial-load.log" \
    || fail "덜 채운 설정 전용 config(${options:-기본}): 로더가 가드로 거부하지 않음 (rc $partial_rc): $(cat "$SCRATCH/partial-load.log")"
done
cp "$SCRATCH/config.full" "$TARGET_SKILL/config.sh"
# 참조 문서가 사라진 런타임: 러너가 어떤 단계도 시작하지 않고 exit 1 로 누락과 복구 방법을 드러낸다(부트스트랩·finalize 포함, .agent-work 미생성)
REF_TARGET="$SCRATCH/ref-missing"; REF_SKILL="$REF_TARGET/.claude/skills/feature"; git init -q "$REF_TARGET"; embedded_install "$REF_TARGET"
sed -i.sedbak 's/^TEST_CMD=.*/TEST_CMD="true"/; s/^LINT_CMD=.*/LINT_CMD="true"/' "$REF_SKILL/config.sh" && rm -f "$REF_SKILL/config.sh.sedbak"
mv "$REF_SKILL/references/done-finalize.md" "$SCRATCH/done-finalize.keep"
for runner_args in "" "--feature ref-x" "--feature ref-x --finalize"; do
  ref_rc=0
  # shellcheck disable=SC2086
  (cd "$REF_TARGET" && bash "$REF_SKILL/scripts/feature-run.sh" $runner_args) > "$SCRATCH/ref-runner.log" 2>&1 || ref_rc=$?
  [ "$ref_rc" = 1 ] && grep -q '필수 참조 문서 누락: references/done-finalize.md' "$SCRATCH/ref-runner.log" && grep -q 'install.sh 로 사본을 복원한다' "$SCRATCH/ref-runner.log" \
    || fail "references 누락: 러너($runner_args)가 누락·복구 방법을 드러내며 exit 1 하지 않음 (rc $ref_rc): $(cat "$SCRATCH/ref-runner.log")"
  [ ! -e "$REF_TARGET/.agent-work" ] && [ ! -e "$SCRATCH/ref-missing-feature-ref-x" ] || fail "references 누락: 러너($runner_args)가 누락 상태에서 작업을 시작함"
done
echo "[OK] 3. 프로젝트 사본 — 기본 backend·선택 설정 없는 러너 시작·템플릿 계약(버전 2)·덜 채운 설정 거부·참조 문서 누락 거부"

# ---------- 3b. 역할별 모델/effort + 선택 conventions 규칙 병합 ----------
sed -i.sedbak 's/^LINT_CMD=.*/LINT_CMD="true"/' "$TARGET_SKILL/config.sh" && rm -f "$TARGET_SKILL/config.sh.sedbak"
sed -i.sedbak 's/^WORKER_EFFORT=.*/WORKER_EFFORT="high"/' "$TARGET_SKILL/config.sh" && rm -f "$TARGET_SKILL/config.sh.sedbak"
sed -i.sedbak 's/^REVIEWER_EFFORT=.*/REVIEWER_EFFORT="low"/' "$TARGET_SKILL/config.sh" && rm -f "$TARGET_SKILL/config.sh.sedbak"
sed -i.sedbak 's/^FIXER_EFFORT=.*/FIXER_EFFORT="high"/' "$TARGET_SKILL/config.sh" && rm -f "$TARGET_SKILL/config.sh.sedbak"
role_efforts="$(bash -c 'source "$1"; printf "%s|%s|%s|%s|%s" "$DESIGNER_EFFORT" "$VALIDATOR_EFFORT" "$WORKER_EFFORT" "$REVIEWER_EFFORT" "$FIXER_EFFORT"' _ "$TARGET_LOADER")"
# 디자이너·검증자 effort 는 배포 템플릿 값을 그대로 기대한다(프로젝트별로 바꾸는 값이라 고정 문자열로 두지 않는다)
src_designer_effort="$(sed -n 's/^DESIGNER_EFFORT="\([^"]*\)".*/\1/p' "$SRC_TEMPLATE")"
src_validator_effort="$(sed -n 's/^VALIDATOR_EFFORT="\([^"]*\)".*/\1/p' "$SRC_TEMPLATE")"
[ "$role_efforts" = "$src_designer_effort|$src_validator_effort|high|low|high" ] || fail "역할별 effort: config 값이 독립적으로 적용되지 않음 ($role_efforts, 기대 $src_designer_effort|$src_validator_effort|high|low|high)"
conventions_without_file="$(bash -c 'source "$1"; load_project_conventions' _ "$TARGET_LOADER")"
[ -z "$conventions_without_file" ] || fail "규칙 병합: conventions.md가 없는데 내용이 생성됨"
worker_rules_without_conventions="$(bash -c 'source "$1"; load_worker_rules' _ "$TARGET_LOADER")"
grep -q '커스텀 규칙' <<< "$worker_rules_without_conventions" || fail "워커 규칙: core_rules.md 누락"
grep -q '\[PROJECT CONVENTIONS\]' <<< "$worker_rules_without_conventions" \
  && fail "워커 규칙: conventions.md가 없는데 구획이 생성됨"
printf '# 프로젝트 컨벤션\n' > "$TARGET/conventions.md"
conventions_with_file="$(bash -c 'source "$1"; load_project_conventions' _ "$TARGET_LOADER")"
grep -q '\[PROJECT CONVENTIONS\]' <<< "$conventions_with_file" || fail "규칙 병합: conventions 구획 누락"
grep -q '프로젝트 컨벤션' <<< "$conventions_with_file" || fail "규칙 병합: conventions.md 내용 누락"
grep -q '커스텀 규칙' <<< "$conventions_with_file" && fail "규칙 분리: core_rules.md가 비워커 규칙에 포함됨"
# 오케스트레이터 훅: 세션당 첫 프롬프트에만 주입(마커는 TMPDIR), 같은 session_id 재호출·--resume 은 무출력, 다른 세션은 다시 주입.
# 파이프라인 child(FEATURE_ROLE_CHILD=1)는 새 세션이어도 무출력 — run_*_role 이 이미 명시 전달한다. session_id 없는 수동 실행은 매번 주입.
HOOK_TMP="$SCRATCH/hook-tmp"; mkdir -p "$HOOK_TMP"
run_conventions_hook() { # session-json → stdout
  printf '%s' "$1" | CLAUDE_PROJECT_DIR="$TARGET" TMPDIR="$HOOK_TMP" bash "$TARGET/.claude/hooks/inject_conventions.sh"
}
orchestrator_rules="$(run_conventions_hook '{"session_id":"orch-1","prompt":"hi"}')"
grep -q '프로젝트 컨벤션' <<< "$orchestrator_rules" || fail "오케스트레이터 규칙: conventions.md 누락"
grep -q '커스텀 규칙' <<< "$orchestrator_rules" && fail "오케스트레이터 규칙: core_rules.md가 주입됨"
[ -z "$(run_conventions_hook '{"session_id":"orch-1","prompt":"second turn"}')" ] || fail "오케스트레이터 규칙: 같은 세션 두 번째 턴에 conventions 가 다시 주입됨"
run_conventions_hook '{"session_id":"orch-2"}' | grep -q '프로젝트 컨벤션' || fail "오케스트레이터 규칙: 다른 세션에 주입되지 않음"
[ -z "$(printf '%s' '{"session_id":"child-1"}' | FEATURE_ROLE_CHILD=1 CLAUDE_PROJECT_DIR="$TARGET" TMPDIR="$HOOK_TMP" bash "$TARGET/.claude/hooks/inject_conventions.sh")" ] \
  || fail "child 중복 주입: FEATURE_ROLE_CHILD=1 인데 훅이 conventions 를 출력함"
[ ! -e "$HOOK_TMP/claude-conventions-injected/child-1" ] || fail "child 중복 주입: child 호출이 세션 마커를 남김"
run_conventions_hook '{}' | grep -q '프로젝트 컨벤션' || fail "오케스트레이터 규칙: session_id 없는 호출이 주입하지 않음"
run_conventions_hook '{}' | grep -q '프로젝트 컨벤션' || fail "오케스트레이터 규칙: session_id 없는 재호출이 주입하지 않음"
# 압축 복구 훅(SessionStart, source=compact): 세션당 1회 주입 정책은 그대로 두고 압축 직후에만 복구 지침을 넣는다.
run_compact_hook() { # project-dir stdin-json [env...] → stdout
  local dir="$1" json="$2"; shift 2
  printf '%s' "$json" | env "$@" CLAUDE_PROJECT_DIR="$dir" TMPDIR="$HOOK_TMP" bash "$dir/.claude/hooks/compact_recovery.sh"
}
(cd "$TARGET" && git add -A >/dev/null 2>&1 && git -c user.email=smoke@test -c user.name=smoke commit -qm fixture >/dev/null 2>&1) || fail "압축 복구 훅: 픽스처 커밋 실패"
compact_out="$(run_compact_hook "$TARGET" '{"session_id":"orch-1","hook_event_name":"SessionStart","source":"compact"}')"
grep -q "$TARGET_SKILL/SKILL.md" <<< "$compact_out" && grep -q "$TARGET_SKILL/references/" <<< "$compact_out" \
  || fail "압축 복구 훅: SKILL.md·references 재확인 지침(절대 경로)이 없음"
# conventions 는 본문이 아니라 경로 + 재확인 지침만 싣는다(훅 출력은 10,000자를 넘으면 잘려 전달된다 — 크기와 무관하게 다시 읽게 한다)
grep -q "$TARGET/conventions.md 를 Read 로" <<< "$compact_out" || fail "압축 복구 훅: 피처 worktree 가 없는데 프로젝트 conventions.md 경로·재확인 지침이 없음"
grep -q '프로젝트 컨벤션' <<< "$compact_out" && fail "압축 복구 훅: conventions 본문을 출력에 실음(경로만 줘야 한다)"
# 큰 conventions.md(10,000자 초과)여도 출력은 한도보다 충분히 작고 본문이 섞이지 않는다
cp "$TARGET/conventions.md" "$SCRATCH/conventions.keep"
awk 'BEGIN { for (i = 0; i < 400; i++) print "- BIG-CONV-RULE 아주 긴 프로젝트 규칙 본문 " i }' >> "$TARGET/conventions.md"
[ "$(wc -m < "$TARGET/conventions.md" | tr -d ' ')" -gt 10000 ] || fail "압축 복구 훅: 큰 conventions 픽스처가 10,000자를 넘지 않음"
compact_big_out="$(run_compact_hook "$TARGET" '{"session_id":"orch-1","source":"compact"}')"
compact_big_chars="$(printf '%s' "$compact_big_out" | wc -m | tr -d ' ')"
[ "$compact_big_chars" -lt 5000 ] || fail "압축 복구 훅: 출력이 ${compact_big_chars}자 — 훅 출력 한도(10,000자)에 가깝다"
grep -q 'BIG-CONV-RULE' <<< "$compact_big_out" && fail "압축 복구 훅: 큰 conventions 본문이 출력에 실림"
grep -q "$TARGET/conventions.md 를 Read 로" <<< "$compact_big_out" || fail "압축 복구 훅: 큰 conventions 에서 경로 안내가 없음"
cp "$SCRATCH/conventions.keep" "$TARGET/conventions.md"
grep -q '커스텀 규칙' <<< "$compact_out" && fail "압축 복구 훅: core_rules.md 가 오케스트레이터에 주입됨"
# 같은 세션의 후속 프롬프트: 압축 뒤에도 UserPromptSubmit 훅은 다시 주입하지 않는다(반복 주입 없음 — 복구는 compact 훅 1회뿐)
[ -z "$(run_conventions_hook '{"session_id":"orch-1","prompt":"after compact"}')" ] || fail "압축 복구 훅: 압축 뒤 UserPromptSubmit 훅이 conventions 를 다시 주입함"
# compact 가 아닌 SessionStart(startup/resume/clear)·source 없는 호출: 무출력(matcher 없이 등록돼도 반복 주입하지 않는다)
for src in startup resume clear; do
  src_json="$(jq -cn --arg s "$src" '{session_id:"orch-1", source:$s}')"
  src_out="$(run_compact_hook "$TARGET" "$src_json")"
  [ -z "$src_out" ] || fail "압축 복구 훅: source=$src 인데 출력함"
done
[ -z "$(run_compact_hook "$TARGET" '{"session_id":"orch-1"}')" ] || fail "압축 복구 훅: source 없는 호출인데 출력함"
# child(FEATURE_ROLE_CHILD=1): 무출력
[ -z "$(run_compact_hook "$TARGET" '{"session_id":"child-1","source":"compact"}' FEATURE_ROLE_CHILD=1)" ] || fail "압축 복구 훅: child 호출에 중복 주입"
# 피처 worktree 가 있으면: 원본 conventions 본문을 넣지 않고(worktree 의 더 최신 규칙을 덮어쓰지 않는다) worktree 사본 경로만 알려 준다
COMPACT_WT="$SCRATCH/target-feature-wt1"
git -C "$TARGET" worktree add -q -b feature/wt1 "$COMPACT_WT" HEAD >/dev/null 2>&1 || fail "압축 복구 훅: 픽스처 worktree 생성 실패"
printf '# worktree 최신 컨벤션 WT-ONLY-RULE\n' > "$COMPACT_WT/conventions.md"
compact_wt_out="$(run_compact_hook "$TARGET" '{"session_id":"orch-1","source":"compact"}')"
grep -q '프로젝트 컨벤션' <<< "$compact_wt_out" && fail "압축 복구 훅: 피처 worktree 가 있는데 원본 conventions 본문을 주입함(잘못된 worktree 규칙 적용)"
grep -q 'WT-ONLY-RULE' <<< "$compact_wt_out" && fail "압축 복구 훅: 임의로 고른 worktree 의 conventions 본문을 주입함"
grep -q "feature-wt1/conventions.md" <<< "$compact_wt_out" && grep -q '임의로 고르지 말고' <<< "$compact_wt_out" \
  || fail "압축 복구 훅: 피처 worktree conventions 경로·재확인 지침이 없음"
# 피처 worktree 가 많아도 후보 목록은 상한까지만 나열하고 출력은 한도보다 충분히 작다
for i in $(seq 2 26); do git -C "$TARGET" worktree add -q -b "feature/wt$i" "$SCRATCH/target-feature-wt$i" HEAD >/dev/null 2>&1 || fail "압축 복구 훅: 픽스처 worktree $i 생성 실패"; done
compact_many_out="$(run_compact_hook "$TARGET" '{"session_id":"orch-1","source":"compact"}')"
[ "$(echo "$compact_many_out" | grep -c '/conventions.md$')" = 20 ] && grep -q '외 6개' <<< "$compact_many_out" \
  || fail "압축 복구 훅: worktree 후보 목록 상한(20개 + 나머지 개수)이 지켜지지 않음"
[ "$(printf '%s' "$compact_many_out" | wc -m | tr -d ' ')" -lt 8000 ] || fail "압축 복구 훅: worktree 가 많을 때 출력이 훅 한도에 가깝다"
for i in $(seq 2 26); do git -C "$TARGET" worktree remove --force "$SCRATCH/target-feature-wt$i" >/dev/null 2>&1; git -C "$TARGET" branch -q -D "feature/wt$i" >/dev/null 2>&1 || true; done
git -C "$TARGET" worktree remove --force "$COMPACT_WT" >/dev/null 2>&1; git -C "$TARGET" branch -q -D feature/wt1 >/dev/null 2>&1 || true
# conventions.md 부재: 스킬 복구 지침만, conventions 블록 없음, exit 0
NOCONV_TARGET="$SCRATCH/noconv"; git init -q "$NOCONV_TARGET"; embedded_install "$NOCONV_TARGET"
noconv_out="$(run_compact_hook "$NOCONV_TARGET" '{"session_id":"x","source":"compact"}')" || fail "압축 복구 훅: conventions.md 부재에서 non-zero 종료"
grep -q 'references/' <<< "$noconv_out" || fail "압축 복구 훅: conventions.md 부재에서 스킬 복구 지침이 없음"
grep -q 'PROJECT CONVENTIONS\|conventions:' <<< "$noconv_out" && fail "압축 복구 훅: conventions.md 가 없는데 conventions 안내가 출력됨"
[ -z "$(printf '%s' '{"session_id":"x"}' | CLAUDE_PROJECT_DIR="$NOCONV_TARGET" TMPDIR="$HOOK_TMP" bash "$NOCONV_TARGET/.claude/hooks/inject_conventions.sh")" ] \
  || fail "conventions 훅: conventions.md 부재인데 출력함"
# run_*_role 의 claude 호출은 FEATURE_ROLE_CHILD=1 을 붙인다 (두 헬퍼 모두)
[ "$(grep -c 'FEATURE_ROLE_CHILD=1 "\$CLAUDE_BIN" -p' "$TARGET_SKILL/scripts/lib/backend/legacy/claude-cli.sh")" = 2 ] || fail "child 중복 주입: run_readonly_json_role/run_edit_role 의 claude 호출에 FEATURE_ROLE_CHILD=1 누락"
grep -Fq '${WORKER_RULES}' "$TARGET_SKILL/prompts/worker-unit.md" || fail "규칙 전달: unit 워커 프롬프트 누락"
grep -Fq '${WORKER_RULES}' "$TARGET_SKILL/prompts/worker-unit-fix.md" || fail "규칙 전달: unit 수정 프롬프트 누락"
grep -Fq '${PROJECT_CONVENTIONS}' "$TARGET_SKILL/prompts/validator-review-design.md" || fail "규칙 전달: 검증자 conventions 누락"
grep -Fq '${PROJECT_CONVENTIONS}' "$TARGET_SKILL/prompts/validator-review-impl.md" || fail "규칙 전달: impl 검증자 conventions 누락"
# 검증자 프로필 오버레이: 세 프로필 파일이 설치되고, 모델별 기본 매핑·명시 프로필·none·오타 실패가 동작하는지
for ov in compact guided conservative; do
  [ -f "$TARGET_SKILL/prompts/validator-overlays/$ov.md" ] || fail "검증자 오버레이 미설치: $ov.md"
done
overlay_sol="$(bash -c 'source "$1"; VALIDATOR_MODEL=gpt-5.6-sol VALIDATOR_PROFILE=""; load_validator_overlay' _ "$TARGET_LOADER")"
grep -q '^\[VALIDATOR PROFILE: compact\]$' <<< "$overlay_sol" || fail "검증자 프로필: sol 기본값이 compact 가 아님"
# 모델별 기본 매핑: gpt-6-astra 는 guided 여야 한다(매핑 누락으로 conservative 로 떨어지던 문제), 매핑에 없는 모델만 conservative
[ "$(bash -c 'source "$1"; VALIDATOR_MODEL=gpt-6-astra VALIDATOR_PROFILE=""; validator_profile' _ "$TARGET_LOADER")" = guided ] || fail "검증자 프로필: gpt-6-astra 기본값이 guided 가 아님"
[ "$(bash -c 'source "$1"; VALIDATOR_MODEL=gpt-6.2-astra VALIDATOR_PROFILE=""; validator_profile' _ "$TARGET_LOADER")" = guided ] || fail "검증자 프로필: gpt-6.2-astra 기본값이 guided 가 아님"
[ "$(bash -c 'source "$1"; VALIDATOR_MODEL=gpt-6.3-astra VALIDATOR_PROFILE=""; validator_profile' _ "$TARGET_LOADER")" = guided ] || fail "검증자 프로필: gpt-6.3-astra 기본값이 guided 가 아님"
[ "$(bash -c 'source "$1"; VALIDATOR_MODEL=some-unknown-model VALIDATOR_PROFILE=""; validator_profile' _ "$TARGET_LOADER")" = conservative ] || fail "검증자 프로필: 매핑에 없는 모델의 기본값이 conservative 가 아님"
# 배포 기본값: 명시 프로필 guided · effort medium, 그리고 명시 프로필과 그 모델의 매핑 기본값이 서로 모순되지 않는다
src_validator_profile="$(sed -n 's/^VALIDATOR_PROFILE="\([^"]*\)".*/\1/p' "$SRC_TEMPLATE")"
[ "$src_validator_effort" = medium ] || fail "검증자 설정: 배포 VALIDATOR_EFFORT 가 medium 이 아님 ($src_validator_effort)"
[ "$src_validator_profile" = guided ] || fail "검증자 설정: 배포 VALIDATOR_PROFILE 이 guided 가 아님 ($src_validator_profile)"
src_validator_model="$(sed -n 's/^VALIDATOR_MODEL="\([^"]*\)".*/\1/p' "$SRC_TEMPLATE")"
[ "$(bash -c 'source "$1"; VALIDATOR_MODEL="$2" VALIDATOR_PROFILE=""; validator_profile' _ "$TARGET_LOADER" "$src_validator_model")" = "$src_validator_profile" ] \
  || fail "검증자 설정: 배포 VALIDATOR_MODEL($src_validator_model)의 매핑 기본값이 명시 VALIDATOR_PROFILE($src_validator_profile)과 다름"
overlay_explicit="$(bash -c 'source "$1"; VALIDATOR_MODEL=gpt-5.6-sol VALIDATOR_PROFILE=guided; load_validator_overlay' _ "$TARGET_LOADER")"
grep -q '^\[VALIDATOR PROFILE: guided\]$' <<< "$overlay_explicit" || fail "검증자 프로필: 명시 VALIDATOR_PROFILE 이 모델 기본값을 덮지 않음"
overlay_none="$(bash -c 'source "$1"; VALIDATOR_PROFILE=none; load_validator_overlay' _ "$TARGET_LOADER")"
[ -z "$overlay_none" ] || fail "검증자 프로필: none 인데 오버레이가 출력됨"
bash -c 'source "$1"; VALIDATOR_PROFILE=no-such-profile; load_validator_overlay' _ "$TARGET_LOADER" >/dev/null 2>&1 \
  && fail "검증자 프로필: 없는 프로필이 조용히 생략됨"
grep -Fq 'VALIDATOR_OVERLAY="$(load_validator_overlay)" || exit 1' "$TARGET_SKILL/scripts/consensus-loop.sh" || fail "검증자 프로필: consensus-loop 오버레이 로딩 누락"
grep -Fq '"$VALIDATOR_OVERLAY"' "$TARGET_SKILL/scripts/consensus-loop.sh" || fail "검증자 프로필: 오버레이가 검증자 프롬프트에 붙지 않음"
# conventions 는 역할 호출 헬퍼(config.sh)로 전달된다 — claude 는 --append-system-prompt, codex 는 프롬프트 앞 블록. 리뷰어는 PROJECT_CONVENTIONS 로 만든 CONVENTIONS 블록을 전달 기록대로(전문·대체·생략 안내) 넘긴다.
grep -Fq 'run_readonly_json_role REVIEWER "reviewer-a$attempt_tag"' "$TARGET_SKILL/scripts/lib/review/reviewer.sh" \
  && grep -Eq 'run_readonly_json_role REVIEWER .*"\$review_conv"' "$TARGET_SKILL/scripts/lib/review/reviewer.sh" \
  && grep -Fq '[ -z "$PROJECT_CONVENTIONS" ] || printf '"'"'%s'"'"' "$PROJECT_CONVENTIONS" | jq -Rsc' "$TARGET_SKILL/scripts/lib/review/reviewer.sh" \
  && grep -Fq 'run_edit_role FIXER "fixer-a$attempt_tag"' "$TARGET_SKILL/scripts/lib/review/fixer.sh" \
  && grep -Eq 'run_edit_role FIXER .*"\$PROJECT_CONVENTIONS"' "$TARGET_SKILL/scripts/lib/review/fixer.sh" \
  && grep -Fq 'run_readonly_json_role VALIDATOR "validator-$TARGET-round-$tag-$(new_invocation_id)"' "$TARGET_SKILL/scripts/consensus-loop.sh" \
  && grep -Fq 'run_edit_role DESIGNER "designer-$TARGET"' "$TARGET_SKILL/scripts/consensus-loop.sh" \
  && grep -Fq -- '--append-system-prompt "$conv"' "$TARGET_SKILL/scripts/lib/backend/legacy/claude-cli.sh" \
  || fail "규칙 전달: 리뷰어/수정자 conventions 전달 누락 또는 세션 이름이 stage/attempt 단위(합의 검증자는 호출별 fresh)가 아님"
# 컨벤션 파일 경로는 본문과 별개로 리뷰어·수정자 프롬프트에 치환된다(basis_refs 인용용). 본문은 여전히 PROJECT_CONVENTIONS 한 번만.
grep -Fq '${CONVENTIONS_FILE}' "$TARGET_SKILL/prompts/reviewer.md" || fail "컨벤션 경로: reviewer.md 에 \${CONVENTIONS_FILE} 없음"
grep -Fq '${CONVENTIONS_FILE}' "$TARGET_SKILL/prompts/fixer.md" || fail "컨벤션 경로: fixer.md 에 \${CONVENTIONS_FILE} 없음"
grep -Fq 'CONVENTIONS_FILE="$CONVENTIONS_REF"' "$TARGET_SKILL/scripts/lib/review/reviewer.sh" \
  && [ "$(grep -c 'CONVENTIONS_FILE="$CONVENTIONS_REF"' "$TARGET_SKILL/scripts/lib/review/reviewer.sh")" = 2 ] \
  && [ "$(grep -c 'CONVENTIONS_FILE="$CONVENTIONS_REF"' "$TARGET_SKILL/scripts/lib/review/fixer.sh")" = 1 ] \
  || fail "컨벤션 경로: impl-review-loop 가 리뷰어·리뷰어 고정 지시·수정자 render_prompt 에 CONVENTIONS_FILE 을 넘기지 않음"
grep -Fq '${PROJECT_CONVENTIONS}' "$TARGET_SKILL/prompts/reviewer.md" && fail "컨벤션 중복 주입: reviewer.md 가 본문을 다시 치환함"
grep -Fq '${PROJECT_CONVENTIONS}' "$TARGET_SKILL/prompts/fixer.md" && fail "컨벤션 중복 주입: fixer.md 가 본문을 다시 치환함"
# 역할 → CLI 라우팅: 모델 이름으로 claude/codex 를 고르고, <ROLE>_CLI 로 덮어쓸 수 있으며, 알 수 없는 이름은 실패한다.
routing="$(bash -c 'source "$1"
  a=$(REVIEWER_MODEL=gpt-6-astra REVIEWER_CLI="" role_cli REVIEWER)
  b=$(REVIEWER_MODEL=claude-sonnet-5 REVIEWER_CLI="" role_cli REVIEWER)
  c=$(WORKER_MODEL=o4-mini WORKER_CLI="" role_cli WORKER)
  d=$(WORKER_MODEL=mystery-1 WORKER_CLI=claude role_cli WORKER)
  e=$(WORKER_MODEL=mystery-1 WORKER_CLI="" role_cli WORKER 2>/dev/null || echo FAIL)
  f=$(WORKER_MODEL=gpt-5.6-luna WORKER_CLI=gemini role_cli WORKER 2>/dev/null || echo FAIL)
  printf "%s|%s|%s|%s|%s|%s" "$a" "$b" "$c" "$d" "$e" "$f"' _ "$TARGET_LOADER")"
[ "$routing" = "codex|claude|codex|claude|FAIL|FAIL" ] || fail "역할 → CLI 라우팅 오류: $routing"
grep -Fq 'require_role_bins REVIEWER FIXER' "$TARGET_SKILL/scripts/impl-review-loop.sh" || fail "설치 확인이 설정된 역할의 CLI 를 따르지 않음(impl-review-loop)"
grep -Fq 'require_role_bins DESIGNER VALIDATOR WORKER REVIEWER FIXER' "$TARGET_SKILL/scripts/feature-run.sh" || fail "설치 확인이 설정된 역할의 CLI 를 따르지 않음(feature-run)"
grep -Fq '.blocking_issues[]?' "$TARGET_SKILL/scripts/consensus-loop.sh" || fail "관찰성: 상세 blocking 이슈 출력 누락"
grep -q 'journal_lines_before' "$TARGET_SKILL/scripts/consensus-loop.sh" || fail "관찰성: 신규 결정 출력 누락"
echo "[OK] 3b. 역할별 모델/effort + 역할→CLI 라우팅 + 선택 conventions + 합의 로그"

# ---------- 7. 삭제 가드 동작 검증 (pre_bash_guard / worker_guard) ----------
BASH_GUARD="$TARGET/.claude/hooks/pre_bash_guard.sh"
run_bash_guard() { printf '{"tool_input":{"command":"%s"}}' "$1" | CLAUDE_PROJECT_DIR="$TARGET" bash "$BASH_GUARD"; }
run_bash_guard 'rm -rf src/legacy' 2>/dev/null && fail "삭제 가드: 플래그 없는 rm 이 통과됨"
run_bash_guard 'git rm old_module.py' 2>/dev/null && fail "삭제 가드: 플래그 없는 git rm 이 통과됨"
run_bash_guard 'rm -rf .agent-work/reviews' 2>/dev/null || fail "삭제 가드: .agent-work 예외 경로가 차단됨"
run_bash_guard 'echo removed' 2>/dev/null || fail "삭제 가드: rm 을 포함하지 않는 명령이 차단됨"
touch "$TARGET/.claude/ALLOW_DELETE"
run_bash_guard 'rm src/legacy/old.txt' 2>/dev/null || fail "삭제 가드: ALLOW_DELETE 플래그가 있는데 차단됨"
[ ! -f "$TARGET/.claude/ALLOW_DELETE" ] || fail "삭제 가드: ALLOW_DELETE 플래그가 1회용으로 소모되지 않음"
run_bash_guard 'until ! pgrep -f run-smokes.sh >/dev/null; do sleep 5; done' 2>/dev/null && fail "대기 가드: pgrep -f 대기 루프가 통과됨"
run_bash_guard 'pkill -f feature-run.sh' 2>/dev/null && fail "대기 가드: pkill -f 가 통과됨"
run_bash_guard 'pgrep -u me -fl node' 2>/dev/null && fail "대기 가드: 다른 옵션 뒤의 pgrep -fl 이 통과됨"
run_bash_guard 'pgrep node' 2>/dev/null || fail "대기 가드: -f 없는 pgrep 이 차단됨"
run_bash_guard "grep -n 'pgrep -f' notes.txt" 2>/dev/null || fail "대기 가드: pgrep -f 문구 검색이 차단됨"
WORKER_GUARD="$TARGET/.codex/hooks/worker_guard.sh"
printf '{"cwd":"%s","tool_input":{"command":["bash","-lc","rm -rf src/legacy"]}}' "$TARGET" \
  | bash "$WORKER_GUARD" 2>/dev/null && fail "worker 가드: rm 이 통과됨"
printf '{"cwd":"%s","tool_input":{"command":["bash","-lc","rm -rf .agent-work/tmp"]}}' "$TARGET" \
  | bash "$WORKER_GUARD" 2>/dev/null || fail "worker 가드: .agent-work 예외 경로가 차단됨"
printf '{"cwd":"%s","tool_input":{"command":["bash","-lc","git commit -m x"]}}' "$TARGET" \
  | bash "$WORKER_GUARD" 2>/dev/null && fail "worker 가드: 워커 커밋이 통과됨"
printf '{"cwd":"%s","tool_input":{"command":["bash","-lc","git add -A"]}}' "$TARGET" \
  | bash "$WORKER_GUARD" 2>/dev/null && fail "worker 가드: 워커 git add 가 통과됨"
printf '{"cwd":"%s","tool_input":{"command":["bash","-lc","git restore --staged src/a.txt"]}}' "$TARGET" \
  | bash "$WORKER_GUARD" 2>/dev/null && fail "worker 가드: 워커 git restore --staged 가 통과됨"
printf '{"cwd":"%s","tool_input":{"command":["bash","-lc","git restore --source=abc123 --worktree -- src/a.txt"]}}' "$TARGET" \
  | bash "$WORKER_GUARD" 2>/dev/null || fail "worker 가드: 작업 트리 전용 restore 가 차단됨"
echo "[OK] 7. 삭제 가드 (pre_bash_guard / worker_guard)"

echo ""
echo "설치 스모크 전부 통과"
