#!/usr/bin/env bash
# =============================================================
# 비용 예산 재검사 — native PreToolUse(PREPARED → DISPATCHING) 경계용. 모델·네트워크 호출 없음. 판정은 scripts/lib/cost-budget.sh 가 한다.
# 파일 경로: .claude/skills/feature/scripts/cost-budget.sh
# 사용법:
#   cost-budget.sh check <request.json>
#       요청이 발행될 때 실린 예산(cost_budget {limits, policy})으로 지금의 지출을 다시 판정한다.
#       exit 0 = 진행(경고는 stderr) / exit 1 = 거부(사유 detail 을 stdout 에 — 요청 state 는 바꾸지 않는다)
# config.sh 를 읽지 않는다 — worktree·피처는 요청에서, WORK_DIR 은 요청 경로(<worktree_root>/<WORK_DIR>/native-agent/requests/<id>.json)에서 worktree_root 기준 상대 경로로 얻는다
#   (부모 수집은 피처 worktree 마다 <worktree>/<WORK_DIR> 를 읽는다 — 절대 경로를 주면 다른 피처 worktree 도 이 피처의 WORK_DIR 로 읽어 그 피처의 요청을 이 피처에 귀속한다).
# =============================================================
set -uo pipefail
COST_BUDGET_SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$COST_BUDGET_SCRIPTS/lib/telemetry.sh"
source "$COST_BUDGET_SCRIPTS/lib/parent-usage.sh"
source "$COST_BUDGET_SCRIPTS/lib/usage-collect.sh"
source "$COST_BUDGET_SCRIPTS/lib/explore-usage.sh"
source "$COST_BUDGET_SCRIPTS/lib/cost-budget.sh"

usage() { sed -n '5,7p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[ "${1:-}" = check ] && [ $# -eq 2 ] || usage
req="$2"
[ -f "$req" ] || { echo "비용 예산 재검사: 요청 파일이 없다: $req"; exit 1; }
budget="$(jq -c '.cost_budget // null' "$req" 2>/dev/null)" || { echo "비용 예산 재검사: 요청 파일을 읽을 수 없다: $req"; exit 1; }
[ "$budget" != null ] || exit 0
PROJECT_ROOT="$(jq -r '.worktree_root // ""' "$req")"; FEATURE_ID="$(jq -r '.feature_id // ""' "$req")"
wd="$(cd "$(dirname "$req")/../.." && pwd -P)" && [ -n "$PROJECT_ROOT" ] && root="$(cd "$PROJECT_ROOT" && pwd -P)" \
  || { echo "비용 예산 재검사: 요청의 WORK_DIR 또는 worktree_root 를 찾지 못했다: $req"; exit 1; }
case "$wd" in
  "$root"/?*) WORK_DIR="${wd#"$root"/}" ;;
  *) echo "비용 예산 재검사: 요청이 worktree_root($PROJECT_ROOT) 아래 WORK_DIR 에 있지 않다: $req"; exit 1 ;;
esac
dec="$(_cost_budget_evaluate "$(jq -c '.limits' <<< "$budget")" "$(jq -r '.policy // "warn"' <<< "$budget")" \
  "$(jq -r '.role' "$req")" "$(jq -r '.model' "$req")" "$(jq -r '.effort' "$req")" "$(jq -r '.label' "$req")" "$wd")" \
  || { echo "비용 예산 재검사를 실행하지 못했다(jq) — dispatch 하지 않는다"; exit 1; }
jq -r '.warnings[] | "[WARN] COST_BUDGET: " + .' <<< "$dec" >&2
[ "$(jq -r '.code' <<< "$dec")" = ADMIT ] && exit 0
printf '%s: %s\n' "$(jq -r '.code' <<< "$dec")" "$(jq -r '.detail' <<< "$dec")"
exit 1
