#!/usr/bin/env bash
# =============================================================
# 스모크: 유료 회귀 승인 게이트(차단·1회용 소모). LLM CLI 호출 없음
# 파일 경로: tests/smoke-regression-approval-gate.sh
# 사용법: bash tests/run-smokes.sh smoke-regression-approval-gate
#   tests/embedded-install.sh 가 만든 프로젝트 사본에서 돈다. 공용 준비: tests/install-smoke-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-smoke-fixture.sh"

# ---------- 12. 유료 회귀 승인 게이트 (실제 LLM 호출 없음) ----------
unset REGRESSION_CONFIG_FILE  # 외부 설정 경로가 이 사례의 전용 설정을 덮어쓰지 않게 한다
GATE_SOURCE="$SCRATCH/gate-source"
source_copy "$SOURCE_ROOT" "$GATE_SOURCE"
# 사본의 설정 디렉터리(또는 그 위)가 링크이면 아래의 설정 초기화·쓰기·승인 파일 삭제가 링크 대상의 사용자 원본을 바꾼다 — 사본에 손대기 전에 멈춘다
config_fixture_own_dir "$GATE_SOURCE" "$GATE_SOURCE/.claude/skills/feature" "$GATE_SOURCE/.claude/feature" "$GATE_SOURCE/tests"
for link in .claude .claude/skills/feature .claude/feature; do
  lc="$SCRATCH/gate/linked-copy-${link//\//-}"; lu="$SCRATCH/gate/linked-user-${link//\//-}"
  mkdir -p "$lu/skills/feature" "$lu/feature" "$lc/tests" "$(dirname "$lc/$link")" || fail "승인 게이트: 디렉터리 링크 사본 준비 실패"
  for f in config.sh feature/config.sh skills/feature/config.sh ALLOW_REAL_LLM_REGRESSION; do printf 'USER_SETTING="keep"\n' > "$lu/$f"; done
  ln -s "$lu" "$lc/$link" && mkdir -p "$lc/.claude/skills/feature" "$lc/.claude/feature" || fail "승인 게이트: 디렉터리 링크 사본 준비 실패"
  if ( config_fixture_own_dir "$lc" "$lc/.claude/skills/feature" "$lc/.claude/feature" "$lc/tests" ) 2> "$SCRATCH/gate/own-dir.err"; then fail "승인 게이트: $link 가 링크인 사본을 거부하지 않았다"; fi
  grep -q '심볼릭 링크' "$SCRATCH/gate/own-dir.err" || fail "승인 게이트: $link 가 링크인 사본의 거부 이유가 링크가 아니다: $(cat "$SCRATCH/gate/own-dir.err")"
  for f in config.sh feature/config.sh skills/feature/config.sh ALLOW_REAL_LLM_REGRESSION; do
    [ "$(cat "$lu/$f")" = 'USER_SETTING="keep"' ] || fail "승인 게이트: $link 링크 대상의 $f 가 바뀌었다"
  done
done
# 작업 트리의 회귀 전용 설정을 쓰지 않는다. 사본에 링크가 있어도 원본은 건드리지 않는다.
config_fixture_write "$GATE_SOURCE/tests/regression.config.sh" printf '%s\n' '# gate smoke: no regression overrides' \
  || fail "승인 게이트: 회귀 설정 격리 실패"
rm -f "$GATE_SOURCE/.claude/ALLOW_REAL_LLM_REGRESSION"
GATE_CFG="$GATE_SOURCE/.claude/skills/feature/config.sh"
GATE_NO_MODEL="$SCRATCH/gate-no-model"
printf '%s\n' '#!/bin/sh' ': > "$GATE_MODEL_CALLED"' 'exit 97' > "$GATE_NO_MODEL"
chmod +x "$GATE_NO_MODEL"
export GATE_MODEL_CALLED="$SCRATCH/gate-model-called" GATE_USER_CONFIG_RAN="$SCRATCH/gate-user-config-ran"
# 회귀 스크립트는 config 를 실제로 source 한다 — 사본의 사용자 설정(명령 치환·native 검증자)을 이 사례가 실행하거나 그 라우팅으로 exit 3 대신 exit 4 가 되지 않게,
# 첫 실행 전에 전용 설정으로 바꾼다. 아래 표식 줄은 바꾸기 전 사용자 설정 자리다(실행되면 표식 파일이 생긴다)
config_fixture_write "$GATE_CFG" printf '%s\n' 'GATE_SEED="$(: > "$GATE_USER_CONFIG_RAN")"' 'VALIDATOR_MODEL="claude-gate"' 'CLAUDE_BACKEND="native"' \
  || fail "승인 게이트: 사용자 설정 자리 준비 실패"
# 사본에는 소스 저장소 표식이 있어 로더가 프로젝트 설정 .claude/feature/config.sh 를 고른다 — 그 자리도 사용자 설정(명령 치환·다른 CLI)으로 채운 뒤 템플릿만 source 하는 전용 파일로 바꾼다
GATE_PROJ_CFG="$GATE_SOURCE/.claude/feature/config.sh"
[ -f "$GATE_SOURCE/rust/crates/feature-contract/Cargo.toml" ] && [ -f "$GATE_PROJ_CFG" ] || fail "승인 게이트: 전제 — 사본에 소스 저장소 표식이나 프로젝트 설정이 없다"
GATE_USER_CLI="$SCRATCH/gate-user-cli"
printf '%s\n' '#!/bin/sh' ': > "$GATE_USER_CONFIG_RAN"' 'exit 97' > "$GATE_USER_CLI"
chmod +x "$GATE_USER_CLI"
config_fixture_write "$GATE_PROJ_CFG" printf '%s\n' 'GATE_PROJ_SEED="$(: > "$GATE_USER_CONFIG_RAN")"' "CLAUDE_BIN=\"$GATE_USER_CLI\"" "CODEX_BIN=\"$GATE_USER_CLI\"" 'VALIDATOR_MODEL="claude-gate"' 'CLAUDE_BACKEND="native"' \
  || fail "승인 게이트: 프로젝트 설정 자리 준비 실패"
config_fixture_write "$GATE_PROJ_CFG" printf '%s\n' \
  'if [ -f "$FEATURE_SKILL_DIR/config.sh" ]; then source "$FEATURE_SKILL_DIR/config.sh" || return 1' \
  'else source "$FEATURE_SKILL_DIR/templates/project/config.sh" || return 1; fi' \
  || fail "승인 게이트: 프로젝트 설정 격리 실패"
# 승인 전에는 검증자·리뷰어 모두 띄울 수 있는 설정(App Server codex)이고, 승인 뒤에는 실제 호출 전에 CHANGE_ME 검사에서 멈춘다(모델을 비우면 요청 설정을 정하지 못해 게이트 앞에서 멈춘다)
config_fixture_write "$GATE_CFG" printf '%s\n' 'REVIEWER_MODEL="gpt-gate"' 'REVIEWER_EFFORT="CHANGE_ME"' 'VALIDATOR_MODEL="gpt-gate"' 'VALIDATOR_EFFORT="CHANGE_ME"' \
  "CLAUDE_BIN=\"$GATE_NO_MODEL\"" "CODEX_BIN=\"$GATE_NO_MODEL\"" \
  || fail "승인 게이트: 전용 설정 준비 실패"
for script in reviewer-regression.sh validator-regression.sh; do
  set +e; bash "$GATE_SOURCE/tests/$script" > "$SCRATCH/gate.log" 2>&1; gate_rc=$?; set -e
  [ "$gate_rc" = 3 ] || fail "승인 게이트($script): 허용 파일 없이 exit 3 이 아님 ($gate_rc)"
  grep -q 'ALLOW_REAL_LLM_REGRESSION' "$SCRATCH/gate.log" || fail "승인 게이트($script): 안내 메시지 누락"
done
[ ! -e "$GATE_USER_CONFIG_RAN" ] || fail "승인 게이트: 전용 설정으로 바꾸기 전의 사용자 설정이 실행됐다"
touch "$GATE_SOURCE/.claude/ALLOW_REAL_LLM_REGRESSION"
set +e; bash "$GATE_SOURCE/tests/reviewer-regression.sh" > "$SCRATCH/gate.log" 2>&1; gate_rc=$?; set -e
[ "$gate_rc" = 1 ] || fail "승인 게이트: 허용 파일이 있는데 게이트를 통과하지 못함 (exit $gate_rc)"
grep -q 'CHANGE_ME' "$SCRATCH/gate.log" && [ ! -e "$GATE_MODEL_CALLED" ] || fail "승인 게이트: CHANGE_ME 검사 이전에 CLI 에 도달함"
[ ! -e "$GATE_USER_CONFIG_RAN" ] || fail "승인 게이트: 승인 뒤 실행에서 바꾸기 전의 사용자 설정이 실행됐거나 그 CLI 가 불렸다"
[ ! -f "$GATE_SOURCE/.claude/ALLOW_REAL_LLM_REGRESSION" ] || fail "승인 게이트: 허용 파일이 1회용으로 소모되지 않음"
ls "$GATE_SOURCE/.agent-work"/ALLOW_REAL_LLM_REGRESSION.used.* >/dev/null 2>&1 || fail "승인 게이트: 소모된 허용 파일 기록이 없음"
echo "[OK] 12. 유료 회귀 승인 게이트 (차단 / 1회용 소모)"

echo ""
echo "smoke-regression-approval-gate 전부 통과"
