#!/usr/bin/env bash
# =============================================================
# Feature Watch 앱 설치: check.sh 와 같은 빌드를 돌린 뒤 묶음을 ~/Applications/Feature Watch.app 으로 복사한다(이전 사본은 교체)
# 사용법: bash apps/feature-watch/scripts/install.sh
# =============================================================
set -euo pipefail
APP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLE="$APP/src-tauri/target/release/bundle/macos/Feature Watch.app"
TARGET="$HOME/Applications/Feature Watch.app"

bash "$APP/scripts/check.sh"
mkdir -p "$HOME/Applications"
STAGE="$(mktemp -d "$HOME/Applications/.feature-watch.XXXXXX")"
cp -R "$BUNDLE" "$STAGE/"
rm -rf "$TARGET"
mv "$STAGE/Feature Watch.app" "$TARGET"
rmdir "$STAGE"
echo "[watch-app] 설치됨: $TARGET (실행: open -b dev.feature-skill.watch 또는 feature-skill watch)"
