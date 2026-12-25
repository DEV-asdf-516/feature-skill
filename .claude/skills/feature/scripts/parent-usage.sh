#!/usr/bin/env bash
# =============================================================
# 부모 오케스트레이터 사용량 도구 — 모델·훅·네트워크 호출 없음. 계산은 scripts/lib/parent-usage.sh 가 하고 이 파일은 인자만 나눈다.
# 파일 경로: .claude/skills/feature/scripts/parent-usage.sh
# 사용법:
#   parent-usage.sh collect <worktree>
#       결속 세션의 전사를 읽기 전용으로 읽어 <worktree>/<WORK_DIR>/parent-usage.jsonl 에 새 요청·바뀐 요청의 행만 덧붙인다(멱등). stdout = 수집 요약 JSON
#   parent-usage.sh analyze [--worktree <dir>]... <transcript.jsonl>...
#       주어진 전사의 세션 단위 offline 분석 JSON(예상 효과 — 실측 절감 아님). 주어진 worktree 의 증거로만 귀속한다. 아무것도 쓰지 않는다
#   parent-usage.sh compare <report-a.json> <report-b.json>
#       두 보고서(post-run-report.json = measured, analyze 출력 = expected)의 필수 지표를 나란히 낸다. 값이 없으면 unobserved. 절감률은 계산하지 않는다
# WORK_DIR 은 환경 값(없으면 .agent-work)이다 — config.sh 를 읽지 않는다.
# =============================================================
set -uo pipefail
PARENT_USAGE_SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${WORK_DIR:-.agent-work}"
source "$PARENT_USAGE_SCRIPTS/lib/telemetry.sh"
source "$PARENT_USAGE_SCRIPTS/lib/parent-usage.sh"
source "$PARENT_USAGE_SCRIPTS/lib/usage-collect.sh"
source "$PARENT_USAGE_SCRIPTS/lib/explore-usage.sh"

usage() { sed -n '4,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

case "${1:-}" in
  collect) [ $# -eq 2 ] || usage; parent_usage_collect "$2" ;;
  analyze) shift; [ $# -gt 0 ] || usage; parent_usage_analyze "$@" ;;
  compare) [ $# -eq 3 ] || usage; parent_usage_compare "$2" "$3" ;;
  *) usage ;;
esac
