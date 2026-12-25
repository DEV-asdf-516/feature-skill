#!/usr/bin/env bash
# =============================================================
# 스모크가 source 하는 런타임 픽스처 — tests/run-smokes.sh 가 한 번 빌드·스테이징한 Rust 런타임(두 실행 파일 + runtime-manifest.json)을 쓴다. 빌드하지 않는다.
# 결과: FEATURE_SMOKE_RUNTIME_DIR(export) = 검증을 통과한 런타임 디렉터리. run-smokes 가 준 값이 없으면 소스 스킬의 bin/ 이다.
#   install.sh·feature-skill update 를 부르는 스모크는 --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" 로 넘기고, 프로젝트 사본이 필요한 스모크는 tests/embedded-install.sh 를 부르며,
#   스킬 디렉터리를 cp -R 하는 스모크는 bin/ 이 함께 복사된다.
# 스테이징된 런타임이 없거나 검증에 실패하면 안내를 stderr 에 내고 exit 1 — source 한 스모크가 끝난다.
# =============================================================
_runtime_fixture_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$_runtime_fixture_root/.claude/skills/feature/scripts/lib/runtime-artifact.sh"
FEATURE_SMOKE_RUNTIME_DIR="${FEATURE_SMOKE_RUNTIME_DIR:-$_runtime_fixture_root/.claude/skills/feature/bin}"
runtime_artifact_verify "$FEATURE_SMOKE_RUNTIME_DIR" || {
  echo "[runtime-fixture] 스테이징된 Rust 런타임이 없거나 무효다($RUNTIME_ARTIFACT_DETAIL) — run tests/run-smokes.sh (런타임 빌드·스테이징은 그 실행기만 한다. 예: bash tests/run-smokes.sh $(basename "$0" .sh))" >&2
  exit 1
}
export FEATURE_SMOKE_RUNTIME_DIR

# 기준 JS 사본(tests/reference-js/e596faf)을 SHA256SUMS 와 저장소의 e596faf git blob 에 모두 묶는다 — 사본과 SHA256SUMS 를 함께 바꿔도 잡힌다.
# 사용: reference_js_verify <기준 JS 디렉터리> — 통과 0, 실패 1(이유는 stderr)
reference_js_verify() {
  local dir="$1" sha path blob listed present
  local expected="schemas/feature-contract.schema.json scripts/codex-app-server.mjs scripts/feature-contract.mjs scripts/vendor/toon/LICENSE scripts/vendor/toon/VENDOR.json scripts/vendor/toon/toon.mjs "
  (cd "$dir" && shasum -a 256 -c SHA256SUMS > /dev/null) || { echo "기준 JS 사본이 SHA256SUMS 와 다르다 — tests/reference-js 를 e596faf 에서 다시 추출하라" >&2; return 1; }
  listed="$(awk '{print $2}' "$dir/SHA256SUMS" | LC_ALL=C sort | tr '\n' ' ')"
  [ "$listed" = "$expected" ] || { echo "기준 JS SHA256SUMS 의 경로가 고정한 여섯 파일(중복·누락 없이)과 다르다: $listed" >&2; return 1; }
  present="$(cd "$dir" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ')"
  [ "$present" = "$expected" ] || { echo "기준 JS 디렉터리의 파일이 고정한 여섯 파일과 다르다: $present" >&2; return 1; }
  git -C "$_runtime_fixture_root" cat-file -e 'e596faf^{commit}' 2> /dev/null \
    || { echo "기준 커밋 e596faf 가 이 저장소에 없다 — 기준 JS 사본을 git blob 과 대조할 수 없다" >&2; return 1; }
  while read -r sha path; do
    blob="$(set -o pipefail; git -C "$_runtime_fixture_root" show "e596faf:.claude/skills/feature/$path" 2> /dev/null | shasum -a 256 | cut -d' ' -f1)" \
      || { echo "e596faf 에서 $path 의 git blob 을 읽지 못했다" >&2; return 1; }
    [ "$blob" = "$sha" ] || { echo "기준 JS $path 의 SHA256SUMS 항목이 e596faf 의 git blob 과 다르다" >&2; return 1; }
  done < "$dir/SHA256SUMS"
}

# 기준 커밋에서 꺼낸 스킬 사본의 검증·리뷰 계약 버전을 현재 스킬의 값으로 맞춘다.
# 두 런타임이 같은 피처를 번갈아 실행하는 스모크는 그 사이에 합의·리뷰 체크포인트가 유효하게 남아야 비교가 성립한다 — 버전이 다르면 기준 런타임이 합의부터 다시 돌려 비교할 정지에 닿지 못한다.
# 사용: runtime_fixture_align_review_contract <기준 스킬 디렉터리> — 통과 0, 실패 1
runtime_fixture_align_review_contract() {
  local dir="$1" current="$_runtime_fixture_root/.claude/skills/feature" pair name schema version
  for pair in VALIDATOR_CONTRACT_VERSION:spec-review REVIEWER_CONTRACT_VERSION:impl-review; do
    name="${pair%%:*}"; schema="$dir/schemas/${pair##*:}.schema.json"
    version="$(sed -n "s/^$name=\([0-9][0-9]*\).*/\1/p" "$current/scripts/lib/runtime.sh")"
    [ -n "$version" ] && grep -q "^$name=[0-9]" "$dir/scripts/lib/runtime.sh" || { echo "[runtime-fixture] $name 을 읽지 못했다" >&2; return 1; }
    awk -v name="$name" -v version="$version" '{ if (index($0, name "=") == 1) sub(/=[0-9]+/, "=" version); print }' "$dir/scripts/lib/runtime.sh" > "$dir/scripts/lib/runtime.sh.aligned" \
      && mv "$dir/scripts/lib/runtime.sh.aligned" "$dir/scripts/lib/runtime.sh" \
      && jq --argjson v "$version" '.properties.schema_version.enum = [$v]' "$schema" > "$schema.aligned" && mv "$schema.aligned" "$schema" || return 1
  done
}
