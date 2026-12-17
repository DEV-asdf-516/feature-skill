#!/usr/bin/env bash
# =============================================================
# Feature Watch 유닛 검사: watch 크레이트(feature-watch-core·feature-watch)의 cargo fmt·clippy·test 를 돌린 뒤, 인자로 받은 스모크를 tests/run-smokes.sh 로 돌린다
# 사용법: bash tests/watch-check.sh [run-smokes.sh 의 이름 패턴...]   예: bash tests/watch-check.sh smoke-watch-register
# 전체 스모크(TEST_CMD)는 이 스크립트를 부르지 않는다. 모델 호출 0회
# =============================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
(cd "$ROOT/rust" \
  && cargo fmt -p feature-watch-core -p feature-watch -- --check \
  && cargo clippy --locked -p feature-watch-core -p feature-watch --all-targets -- -D warnings \
  && cargo test --locked -p feature-watch-core -p feature-watch) || { echo "[watch-check] watch 크레이트 검사 실패" >&2; exit 1; }
[ "$#" = 0 ] || exec bash "$ROOT/tests/run-smokes.sh" "$@"
