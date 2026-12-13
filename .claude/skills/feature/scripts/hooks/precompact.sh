#!/usr/bin/env bash
# =============================================================
# PreCompact 훅(matcher 없음 — 수동·자동 압축 모두): 세션에 결속된 진행 중 피처의 상태 줄을 압축 요약 지침으로 낸다.
# 파일 경로: .claude/skills/feature/scripts/hooks/precompact.sh (설정 템플릿이 스킬 경로로 등록한다 — 스킬 업데이트가 그대로 반영된다)
# 본문은 scripts/feature-recovery.sh precompact 가 만든다(읽기 전용, 최대 10,000자 미만). 공용 버전이면 그 버전에 결속된 피처만 낸다. 결속 피처가 없거나 child(FEATURE_ROLE_CHILD=1)면 무출력.
# 결정(decision) 필드를 내지 않고 항상 exit 0 — 압축을 막지 않는다. PostCompact 는 결정 제어가 없어 쓰지 않는다(압축 관측은 전사의 compact_boundary).
# =============================================================
[ "${FEATURE_ROLE_CHILD:-}" = 1 ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0
sid=""
[ -t 0 ] || sid="$(jq -r '.session_id // empty' 2>/dev/null || true)"
[ -n "$sid" ] || exit 0
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/feature-recovery.sh" precompact "$sid" 2>/dev/null || true
exit 0
