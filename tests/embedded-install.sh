#!/usr/bin/env bash
# =============================================================
# 테스트 전용: 프로젝트에 스킬 사본(프로젝트 안의 .claude/skills/feature 배치)을 만든다 — 공용 설치로 바뀌기 전의 install.sh 가 복사하던 것과 같은 파일들이다.
# 사용: bash tests/embedded-install.sh <git 저장소> [소스 트리]   (소스 트리의 지금 내용을 복사한다 — 기본값은 이 저장소의 작업 트리다. 빌드·커밋·모델 호출 없음)
# config.sh 는 이 저장소 작업 트리에서 복사할 때만 HEAD 템플릿으로 바꾼다(tests/config-fixture.sh). 다른 소스 트리(커밋에서 꺼낸 트리)는 그 트리의 것을 그대로 쓴다.
# 실행 파일은 tests/runtime-fixture.sh 가 준 미리 빌드된 런타임이다 — 없으면 그 안내를 내고 실패한다.
# 설치기가 아니다: 새 저장소만 다룬다(있는 파일은 덮어쓴다). 사용자 파일 보존·이관·검사는 feature-skill init 의 몫이다.
# =============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/runtime-fixture.sh"
source "$(dirname "${BASH_SOURCE[0]}")/config-fixture.sh"
{ [ "$#" = 1 ] || [ "$#" = 2 ]; } && target="$(cd "$1" && git rev-parse --show-toplevel)" && root="$(cd "${2:-$_runtime_fixture_root}" && pwd)" \
  || { echo "사용법: bash tests/embedded-install.sh <git 저장소> [소스 트리]" >&2; exit 1; }
skill="$target/.claude/skills/feature"
mkdir -p "$skill" "$target/.claude/skills/feature-patch" "$target/.claude/hooks" "$target/.codex/hooks"
for entry in SKILL.md prompts schemas scripts references agents templates; do cp -R "$root/.claude/skills/feature/$entry" "$skill/"; done
if [ "$root" -ef "$_config_fixture_root" ]; then
  config_fixture_reset "$skill/config.sh"
else
  cp -R "$root/.claude/skills/feature/config.sh" "$skill/"
fi
runtime_artifact_copy "$FEATURE_SMOKE_RUNTIME_DIR" "$skill/bin" || { echo "[embedded-install] $RUNTIME_ARTIFACT_DETAIL" >&2; exit 1; }
chmod +x "$skill"/scripts/*.sh "$skill"/scripts/hooks/*.sh
cp "$root/.claude/skills/feature-patch/SKILL.md" "$target/.claude/skills/feature-patch/SKILL.md"
for hook in inject_conventions.sh pre_bash_guard.sh compact_recovery.sh feature_native_agent.sh feature_native_wake.sh feature_continuation_notice.sh feature_watch_question.sh core_rules.md; do
  cp -p "$root/.claude/hooks/$hook" "$target/.claude/hooks/$hook"
done
cp "$root/.claude/settings.json" "$target/.claude/settings.json"
cp -p "$root/.codex/hooks/worker_guard.sh" "$target/.codex/hooks/worker_guard.sh"
cp "$root/.codex/hooks.json" "$target/.codex/hooks.json"
cp -p "$root/feature-live" "$target/feature-live"
printf '.agent-work/\n' >> "$target/.gitignore"
# 부른 쪽의 경로·세션 변수가 정의 위치와 재시작 판정에 섞이지 않게 한다
(cd "$target" && env -u FEATURE_PROJECT_ROOT -u FEATURE_ORIGIN_ROOT -u FEATURE_NATIVE_AGENTS_DIR -u FEATURE_CONFIG_QUERY_ONLY_PID -u CLAUDE_PID -u CLAUDE_PROJECT_DIR -u BASH_ENV -u ENV \
  bash "$skill/scripts/native-agent-bridge.sh" prepare-agents)
