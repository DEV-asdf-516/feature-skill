# =============================================================
# tests/regression.config.sh — 유료 회귀(validator-/reviewer-/worker-regression.sh) 전용 역할 설정.
#
# 회귀는 기본으로 운영 설정(.claude/skills/feature/config.sh)의 역할 모델·effort·CLI 를 그대로 쓴다.
# 여기 적은 값만 그 위에 덮어쓴다(빈 값 = 운영 값 그대로). 운영 config.sh 는 바꾸지 않는다.
# --conditions production 으로 돌리면 이 파일을 읽지 않는다.
#
# 주의: 운영과 다른 모델·effort 로 돈 회귀 결과는 "운영 설정이 판정 경계를 지키는가"의 증거가 아니다.
#   하네스 경로·픽스처 회귀를 싸게 확인하는 용도다. 덮어쓴 값은 회귀 시작과 마지막 집계에 [REGRESSION CONFIG] 로 표시된다.
#
# 형식: 이 파일은 source 하지 않고 값만 읽는다. 한 줄에 KEY="값" 하나, 값은 영문·숫자·. _ : / - 만.
# 허용 키: REGRESSION_<ROLE>_<FIELD> — ROLE ∈ VALIDATOR REVIEWER FIXER WORKER, FIELD ∈ MODEL EFFORT CLI(claude|codex).
#   모르는 키·형식이 틀린 값은 승인 파일(ALLOW_REAL_LLM_REGRESSION)을 소모하기 전에 실패한다.
#   MODEL 만 바꾸고 CLI 를 비우면 CLI 는 운영 규칙대로 정해진다(<ROLE>_CLI 가 비어 있으면 모델 이름으로).
#   운영 config 에 <ROLE>_CLI 가 고정돼 있는데 다른 CLI 의 모델로 바꾸면 CLI 도 같이 적는다.
# 다른 파일을 쓰려면: REGRESSION_CONFIG_FILE=/path/to/file bash tests/worker-regression.sh
# 사용 역할: validator-regression → VALIDATOR, reviewer-regression → REVIEWER·FIXER, worker-regression → WORKER
# =============================================================

REGRESSION_VALIDATOR_MODEL="gpt-6-sol"
REGRESSION_VALIDATOR_EFFORT="medium"
REGRESSION_VALIDATOR_CLI=""

REGRESSION_REVIEWER_MODEL="gpt-6-sol"
REGRESSION_REVIEWER_EFFORT="medium"
REGRESSION_REVIEWER_CLI=""

REGRESSION_FIXER_MODEL="claude-sonnet-5-5"
REGRESSION_FIXER_EFFORT="medium"
REGRESSION_FIXER_CLI=""

REGRESSION_WORKER_MODEL="claude-sonnet-5-5"
REGRESSION_WORKER_EFFORT="medium"
REGRESSION_WORKER_CLI=""
