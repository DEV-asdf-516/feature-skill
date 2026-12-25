#!/usr/bin/env bash
# =============================================================
# 설치·런타임 검사 스모크의 공용 준비 — 임시 작업 폴더·계약 픽스처·값을 채운 스킬 사본·프로젝트 사본 설치 도우미
# 파일 경로: tests/install-smoke-fixture.sh
# tests/install-smoke.sh 와 그 파일에서 떼어 낸 런타임 검사 스모크들이 source 한다. 직접 실행하지 않는다.
# =============================================================
set -euo pipefail
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다

SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/install-smoke-XXXXXX")"
SCRATCH="$(cd "$SCRATCH" && pwd -P)"
trap 'shared_layout_remove "$SCRATCH"' EXIT
fail() { echo "[FAIL] $1" >&2; exit 1; }
# run-smokes 가 한 번 빌드·스테이징한 Rust 런타임 — 설치 사례와 프로젝트 사본이 이것을 쓴다(실제 빌드는 A4 만 한다)
source "$SOURCE_ROOT/tests/runtime-fixture.sh"
source "$SOURCE_ROOT/tests/shared-layout-fixture.sh"
# 소스 저장소 사본: 빌드 산출물(rust/target)은 사본에 필요 없다
source_copy() { # source-root dest
  mkdir -p "$2" && tar -C "$1" --exclude ./rust/target -cf - . | tar -C "$2" -xf -
}
# 계약 버전은 scripts/lib/runtime.sh 에서 읽는다 — 프롬프트 계약이 바뀌어 버전이 오를 때 픽스처가 같이 따라가야 한다
SOURCE_RUNTIME_LIB="$SOURCE_ROOT/.claude/skills/feature/scripts/lib/runtime.sh"
VALIDATOR_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$SOURCE_RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEWER_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$SOURCE_RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
# 합의 PASS 픽스처: 러너의 stage 결정은 파일명이 아니라 consensus-<target>.json 체크포인트(+입력 지문·리뷰 내용)를 본다.
# 가짜 검증자(codex)가 PASS 리뷰를 실제 -o 경로에 쓰게 해 합의 루프를 한 번 돌려 체크포인트를 만든다.
# (read-only 헬퍼는 invocation 전용 임시 -o 만 이번 결과로 인정하므로 미리 깔아 둔 파일·no-op codex 로는 PASS 가 만들어지지 않는다.)
FAKE_PASS_CODEX="$SCRATCH/fake-codex-pass"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done' \
  '[ -n "$out" ] || exit 9' \
  'printf '\''{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n'\'' "$FAKE_PASS_CONTRACT" > "$out"' \
  > "$FAKE_PASS_CODEX"
chmod +x "$FAKE_PASS_CODEX"
fake_consensus_pass() { # target-root design|impl
  local root="$1" t="$2" cfg
  cfg="$root/.claude/skills/feature/config.sh"
  mkdir -p "$root/.agent-work/reviews"
  cp "$cfg" "$cfg.fixture-keep"
  sed -i.sedbak "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$FAKE_PASS_CODEX\"|" "$cfg" && rm -f "$cfg.sedbak"
  (cd "$root" && FAKE_PASS_CONTRACT="$VALIDATOR_CONTRACT" FEATURE_LIVE_TEE=1 bash .claude/skills/feature/scripts/consensus-loop.sh "$t") >/dev/null 2>&1 \
    || { mv "$cfg.fixture-keep" "$cfg"; fail "픽스처: $t 합의 PASS 체크포인트 생성 실패 ($root)"; }
  mv "$cfg.fixture-keep" "$cfg"
}
# 피처 계약 픽스처(tests/contract-fixture.sh — 초안·원장만 쓰고 정본은 러너의 수용 함수가 만든다). 실행 projection(feature-scope.json·
# implementation-units.json)은 러너가 워커 진입 때 정본에서 만든다 — 픽스처는 manifest 를 쓰지 않는다.
source "$SOURCE_ROOT/tests/contract-fixture.sh"
SMOKE_FID="install-smoke"
SMOKE_TRUE_TEST="$SCRATCH/smoke-true-test.sh"   # unit 01-all 의 targeted test argv(bash <경로>) — 항상 통과
printf '#!/usr/bin/env bash\nexit 0\n' > "$SMOKE_TRUE_TEST"
smoke_feature_id() { # target-root — 러너가 계약 feature_id 를 대조할 피처 id
  mkdir -p "$1/.agent-work" && [ -f "$1/.agent-work/feature.json" ] || printf '{"feature":"%s"}\n' "$SMOKE_FID" > "$1/.agent-work/feature.json"
}
# 구현 계약 픽스처: unit 하나(01-all)가 주어진 파일 전부를 소유한다(단일 워커 시절의 동작을 그대로 재현). 초안을 러너의 수용 함수로 정본으로 만든다.
# 파일 항목이 '/' 로 끝나면 NEW_FILE_ROOT 다.
fake_contract() { # target-root file...
  local root="$1" files; shift
  files="$(IFS=,; printf '%s' "$*")"
  smoke_feature_id "$root"
  contract_fixture_impl "$root" "$SMOKE_FID" "01-all:$files:$SMOKE_TRUE_TEST" && contract_fixture_accept "$root" "$SMOKE_FID" 1 \
    || fail "픽스처: 구현 계약 수용 실패 ($root)"
}
# 러너 없이 루프만 도는 사례의 실행 projection — 러너가 워커 진입 때 쓰는 것과 같은 함수(contract_project)로 정본에서 만든다
fake_projection() { # target-root
  (cd "$1" && source .claude/skills/feature/scripts/lib/bootstrap.sh && contract_project "$WORK_DIR") >/dev/null || fail "픽스처: projection 생성 실패 ($1)"
}

TARGET="$SCRATCH/target"
TARGET_SKILL="$TARGET/.claude/skills/feature"
TARGET_LOADER="$TARGET_SKILL/scripts/lib/bootstrap.sh"
git init -q "$TARGET"
# 로더는 항상 <스킬>/config.sh 를 읽는다 — 가드(CHANGE_ME)를 지나려면 스킬 디렉터리 사본의 config.sh 를 배포 템플릿으로 바꿔 채우고 그 사본의 로더를 source 한다.
# 대상 config.sh 는 건드리지 않는다. 대상 프로젝트를 봐야 하면 호출 쪽이 FEATURE_PROJECT_ROOT=<대상 루트> 를 준다.
filled_skill_copy() { # skill-dir copy-dir(없는 경로) → stdout: 사본 로더 경로
  mkdir -p "$(dirname "$2")" && cp -R "$1" "$2"
  config_fixture_reset "$2/config.sh" && config_fixture_set "$2/config.sh" TEST_CMD true LINT_CMD true
  printf '%s' "$2/scripts/lib/bootstrap.sh"
}

SRC_SKILL="$SOURCE_ROOT/.claude/skills/feature"
SRC_TEMPLATE="$SCRATCH/template-config.sh"   # 배포 기본값은 작업 트리의 config.sh(사용자 편집 파일)가 아니라 HEAD 템플릿에서 읽는다
config_fixture_template > "$SRC_TEMPLATE" || fail "배포 설정 템플릿을 읽지 못함"
embedded_install() { bash "$SOURCE_ROOT/tests/embedded-install.sh" "$1" >/dev/null 2>&1 || fail "프로젝트 사본 준비 실패: $1"; } # target
ref_hint_ok() { # output-file status-pattern reference-name
  local line path
  line="$(grep "^\[SKILL REFERENCE\] $2" "$1" | tail -1)"
  [ -n "$line" ] || return 1
  path="$(printf '%s' "$line" | grep -oE "/[^ ,]*/references/$3")" || return 1
  [ -s "$path" ]
}
