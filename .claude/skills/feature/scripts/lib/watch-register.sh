#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/watch-register.sh — Feature Watch 감시 목록에 프로젝트를 자동 등록한다(실패해도 명령의 결과를 바꾸지 않는다)
# 관리 명령(scripts/feature-skill.sh — init)과 러너(feature-run.sh — 일반 실행)가 source 한다. lib/runtime-artifact.sh 가 먼저 있어야 한다. 정의뿐이다.
# 등록 기록(<home>/watch/projects.json)의 형식·잠금·정체성은 런타임 실행 파일 feature-watch 만 안다 — 이 파일은 부를지만 정하고 출력은 버린다.
# =============================================================

watch_register_init() { # project-root — 성공한 init 의 원본 저장소를 등록한다
  { "$(runtime_bin feature-watch)" register --via INIT --path "$1"; } > /dev/null 2>&1 || true
  return 0
}

watch_register_run() { # 일반 실행의 원본·worktree·WORK_DIR 을 등록한다. 읽기 전용·기록 전용 모드는 등록하지 않는다
  [ "${CONTRACT_IMPACT:-0}" != 1 ] && [ -z "${RECORD_DECISION_INPUT:-}${CONTRACT_CHANGE_APPLY:-}${CONTRACT_CHANGE_RESTORE:-}" ] \
    && [ "${CONTRACT_CHANGE_HOLD:-0}" != 1 ] && [ "${SUPERSEDE_DOC_GAP:-0}" != 1 ] && [ "${COST_REPORT:-0}" != 1 ] || return 0
  { "$(runtime_bin feature-watch)" register --via RUN --worktree "$ROOT" --work-dir "$WORK_DIR"; } > /dev/null 2>&1 || true
  return 0
}
