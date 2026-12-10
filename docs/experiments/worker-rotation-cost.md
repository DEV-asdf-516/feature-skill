# native 워커 세션 교체 상한의 비용 비교 실험

상태: 절차만 정했고 비교 결과는 아직 없다.

`WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS` 를 바꿔 가며 같은 피처를 돌려 비용·품질을 비교하는 절차다. 비교 스크립트는 없다. 아래 위치의 값을 사람이 대조한다. 어느 값이 최적인지·얼마나 절감되는지는 이 절차의 결과로만 판단하고 미리 정하지 않는다.

- 실험군: Baseline = 기존 정책, A = `200000`, B = `300000`, C = `400000`, D = `600000`, E = `800000`.
  - Baseline(기존 정책)은 이 기능 이전의 스킬 코드(커밋 `16b8912`)로 실행한다. unit 의 마지막 워커 호출 한 행의 `context_last_turn` 만 고정 임계치(1,000,000)와 비교하는 판정이다. 그 코드의 usage 행에는 `context_peak`, `unit_id`, `worker_generation` 이 없고 `post-run-report.json` 에 `worker_sessions` 절도 없으므로, Baseline 과는 `cost_summary`, `verification_summary`, 리뷰 이슈만 비교한다.
  - `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0` 은 Baseline 이 아니다. 이 코드에서 절대 상한만 끈 판정(unit, 세대, Agent 의 모든 호출 행의 `context_peak` 를 고정 임계치와 비교)이라, 앞선 호출의 초과·압축 전 증가가 이미 반영된다. 이 차이까지 나눠 보려면 별도 군(예: A0 = `0`)으로 둔다.
- 지정 방법: native 요청마다 러너가 다시 실행되므로, 환경 변수로 줄 때는 매 실행 명령에 붙인다(예: `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=300000 bash .claude/skills/feature/scripts/feature-run.sh`). 빠뜨린 실행은 기본값 400000 으로 판단한다. 실험군 동안 고정하려면 `config.sh` 의 같은 줄 값을 바꾼다.
- 같은 조건: 실험군 사이에 워커·리뷰어·수정자 모델과 effort, 기준 코드(같은 커밋에서 시작하는 새 worktree), 같은 합의 문서(구현 계약)와 implementation units 를 그대로 둔다. 실험군마다 새 피처 실행으로 시작한다.
- 비교 지표 위치: `post-run-report.json` 의 `cost_summary`(`by_role`, `fixer`, `reviewer`, `worker_fix_turns`), `worker_sessions`(세대별 호출, `context_peak_max`, 압축 횟수, `rotations`), `verification_summary`(테스트 실패·수정 턴), `failure_analysis` 의 `REVIEW_ISSUE.by_category`(리뷰 이슈 category). 원자료는 `usage.jsonl`, `usage-summary.json` 이다.
- 판정 기준: Worker 비용만 줄고 Reviewer·Fixer 비용(또는 리뷰 이슈·수정 턴)이 늘면 절감으로 보지 않는다. 피처 전체(모든 역할) 추정 비용과 검증 결과를 함께 놓고 판단한다. 추정 비용은 API 표준 요금 환산이며 실제 청구액이 아니다.
- 유료 실행: 실험은 실제 모델을 부르므로 사용자가 승인한 뒤에만 실행한다.
