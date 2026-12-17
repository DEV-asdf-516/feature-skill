#!/usr/bin/env bash
# =============================================================
# Feature Watch 앱 검사: Tauri CLI 2 확인 → rust/ 의 feature-watch 릴리스 빌드 → 앱 크레이트 fmt·clippy·test → .app 묶음 빌드
# 사용법: bash apps/feature-watch/scripts/check.sh
# 앱 유닛의 targeted test 에서만 돈다. 전체 스모크(TEST_CMD)는 이 스크립트를 부르지 않는다. 모델 호출 0회
# =============================================================
set -euo pipefail
APP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$APP/../.." && pwd)"
BUNDLE="$APP/src-tauri/target/release/bundle/macos/Feature Watch.app"

case "$(cargo tauri --version 2>/dev/null)" in
  "tauri-cli 2."*) ;;
  *) echo "[watch-app] Tauri CLI 2 가 없다. 먼저 설치한다: cargo install tauri-cli --version ^2 --locked" >&2; exit 1;;
esac

(cd "$ROOT/rust" && cargo build --locked --release -p feature-watch)
export FEATURE_WATCH_BIN="$ROOT/rust/target/release/feature-watch"

cd "$APP/src-tauri"
cargo fmt -- --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo tauri build --bundles app -- --locked
[ -d "$BUNDLE" ] || { echo "[watch-app] 앱 묶음이 없다: $BUNDLE" >&2; exit 1; }
echo "[watch-app] OK: $BUNDLE"
