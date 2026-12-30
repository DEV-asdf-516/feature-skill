#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/config-defaults.sh — 이 버전의 선택 설정 기본값과 필수 설정 이름(이 파일에만 적는다)
# 공용 배치에서만 쓴다: scripts/lib/bootstrap.sh 가 프로젝트 config.sh 를 읽은 뒤 기본값을 채운다. 먼저 채우면 프로젝트의 NAME="${NAME:-값}" 줄이 무시된다.
# 줄이 없다는 사실에 이미 뜻이 있는 선택 설정(런타임이 ${NAME:-…} 로 읽는 것)은 여기 적지 않고 정의되지 않은 채로 둔다.
# =============================================================
FEATURE_CONFIG_REQUIRED="DESIGN_REVISION_MODEL DESIGNER_EFFORT VALIDATOR_MODEL VALIDATOR_EFFORT WORKER_MODEL WORKER_EFFORT REVIEWER_MODEL REVIEWER_EFFORT FIXER_MODEL FIXER_EFFORT TEST_CMD LINT_CMD"
# 모델을 올릴 때 프로젝트마다 설정을 고치지 않도록 역할 설정은 이 버전의 템플릿 값을 기본값으로 쓴다. init 은 새 프로젝트 설정에서 이 줄들을 주석으로 둔다
FEATURE_CONFIG_TEMPLATE_DEFAULTS="DESIGN_REVISION_MODEL DESIGNER_EFFORT VALIDATOR_MODEL VALIDATOR_EFFORT VALIDATOR_PROFILE WORKER_MODEL WORKER_EFFORT REVIEWER_MODEL REVIEWER_EFFORT FIXER_MODEL FIXER_EFFORT TEST_ENV_FAILURE_PATTERN"

feature_config_defaults_apply() { # 정의되지 않은 이름에만 값을 준다 — 빈 값은 사용자가 정한 값이다
  local _feature_cd_name
  for _feature_cd_name in $FEATURE_CONFIG_TEMPLATE_DEFAULTS; do
    [ -z "${!_feature_cd_name+x}" ] || continue
    printf -v "$_feature_cd_name" '%s' "$(sed -n "s/^$_feature_cd_name=\"\([^\"]*\)\".*/\1/p" "$FEATURE_SKILL_DIR/templates/project/config.sh")"
  done
  [ -n "${CLAUDE_BIN+x}" ] || CLAUDE_BIN="claude"
  [ -n "${CODEX_BIN+x}" ] || CODEX_BIN="codex"
  [ -n "${DESIGNER_SERVICE_TIER+x}" ] || DESIGNER_SERVICE_TIER=""
  [ -n "${VALIDATOR_SERVICE_TIER+x}" ] || VALIDATOR_SERVICE_TIER=""
  [ -n "${WORKER_SERVICE_TIER+x}" ] || WORKER_SERVICE_TIER=""
  [ -n "${REVIEWER_SERVICE_TIER+x}" ] || REVIEWER_SERVICE_TIER=""
  [ -n "${FIXER_SERVICE_TIER+x}" ] || FIXER_SERVICE_TIER=""
  [ -n "${MAX_SPEC_ROUNDS+x}" ] || MAX_SPEC_ROUNDS=1
  [ -n "${MAX_SPEC_TECHNICAL_REPAIR_ROUNDS+x}" ] || MAX_SPEC_TECHNICAL_REPAIR_ROUNDS=1
  [ -n "${MAX_IMPL_ROUNDS+x}" ] || MAX_IMPL_ROUNDS=1
  [ -n "${MAX_TEST_RETRIES+x}" ] || MAX_TEST_RETRIES=1
  [ -n "${WORK_DIR+x}" ] || WORK_DIR=".agent-work"
  [ -n "${NTFY_URL+x}" ] || NTFY_URL="https://ntfy.sh"
  [ -n "${NTFY_TIMEOUT+x}" ] || NTFY_TIMEOUT=5
  [ -n "${NTFY_CURL_BIN+x}" ] || NTFY_CURL_BIN="curl"
  [ -n "${CORE_RULES_FILE+x}" ] || CORE_RULES_FILE="$PROJECT_ROOT/.claude/hooks/core_rules.md"
}
