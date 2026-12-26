#!/usr/bin/env bash
# feature-skill 저장소 자신을 /feature 로 고칠 때의 설정. 배포 템플릿(.claude/skills/feature/config.sh)에는 이 저장소 전용 값을 적지 않는다.
# 템플릿의 자리는 배치마다 다르다: 저장소 안의 스킬은 config.sh, 설치된 공용 런타임은 templates/project/config.sh
if [ -f "$FEATURE_SKILL_DIR/config.sh" ]; then source "$FEATURE_SKILL_DIR/config.sh" || return 1
else source "$FEATURE_SKILL_DIR/templates/project/config.sh" || return 1; fi
TEST_CMD="bash tests/run-smokes.sh --fail-fast"
LINT_CMD="git ls-files -z '*.sh' | xargs -0 -n1 bash -n"
CONTRACT_PREFLIGHT_CMD="bash tests/contract-preflight.sh"
