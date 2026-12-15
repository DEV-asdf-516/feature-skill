# native 워커 세션 교체 상한의 비용 비교 실험

상태: 절차와 보관된 실행 기록의 관측만 있다. 같은 조건의 비교 실행(유료)은 아직 없다. 기본값은 바꾸지 않았다(아래 "권장").

## 보관된 실행 기록의 관측 (2026-12-14, 이 머신의 `.agent-work`·archive 의 usage.jsonl·worker-session.json·native 전사)

- 교체 기록 49건(unit 경계 42, 후속 경계 7)의 사유는 전부 `native_absolute_cap` 이다. `WORKER_SESSION_ROTATE_POLICY=cost` 로 돈 실행과 `worker-rotation-decisions.jsonl` 은 없다.
- native 워커 세대 87개: 세대당 호출 중앙값 3, 첫 요청 컨텍스트(`context_first_turn`) 중앙값 약 41k 토큰, 세대 최대 컨텍스트 중앙값 약 442k 토큰. native 행의 `context_window` 는 관측되지 않아 비율 기준은 쓰이지 않고 400k 상한이 실제 교체 조건이다.
- 비용 식을 다시 계산할 수 있는 입력(`context_first_turn` 등)이 있는 usage 파일은 14개뿐이다.
- native 워커 전사 91개의 도구 출력: 범위 `sed` 24%, `Read` 통읽기 18%, `cat` 13%, 테스트 실행 12%, `grep` 7%(도구 출력 바이트 기준). 이미지 외에 한 번에 큰 출력은 드물고 중간 크기 읽기가 여러 번 쌓인다.
- 한계: 바이트는 토큰이 아니고 추정 비용은 API 표준 요금 환산이다. 품질(규칙 준수·리뷰 지적·완료율) 비교는 이 관측으로 할 수 없다.

## 비교 군

- 현재 설정(threshold 정책, native 상한 400000)
- 상한 150000
- `WORKER_SESSION_ROTATE_POLICY=cost`(상한 400000)
- 상한 150000 + cost
- 필요하면 상한 200000·300000·600000 을 더한다. `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0` 은 절대 상한만 끈 판정이라 기존 정책 군이 아니다.

## 절차

- 지정 방법: native 요청마다 러너가 다시 실행되므로, 환경 변수로 줄 때는 매 실행 명령에 붙인다(예: `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=150000 bash .claude/skills/feature/scripts/feature-run.sh …`). 빠뜨린 실행은 기본값으로 판단한다. 프로젝트 `config.sh` 의 명시 값을 덮어쓰지 않는다.
- 같은 조건: 군 사이에 워커·리뷰어·수정자 모델과 effort, backend, 기준 코드(같은 커밋에서 시작하는 새 worktree), 같은 구현 계약과 implementation units 를 그대로 둔다. 군마다 새 피처 실행으로 시작한다.
- 비교 지표 위치: `post-run-report.json` 의 `cost_summary`(`by_role`, `fixer`, `reviewer`, `worker_fix_turns`, `role_prompt_delivery.*.blocks_by_kind`, `tool_output`), `worker_sessions`(세대별 호출, `context_peak_max`, 압축 횟수, `rotations`), `verification_summary`, 비용 정책이면 `worker-rotation-decisions.jsonl`(경계마다 실제 결과 한 줄 — 교체는 세대를 올린 뒤에만 rotate, 뒤 검사로 막히면 keep 과 `rotation_prevented: …`).
- 판정 기준: Worker 비용만 줄고 Reviewer·Fixer 비용(또는 리뷰 이슈·수정 턴)이 늘면 절감으로 보지 않는다. 새 세션의 첫 요청 컨텍스트·캐시 쓰기·재탐색·남은 작업·실행 시간·완료율까지 함께 본다. 캐시 읽기만 줄고 총비용이나 품질이 나빠지는 설정은 채택하지 않는다.
- 유료 실행: 실험은 실제 모델을 부르므로 사용자가 승인한 뒤에만 실행한다.

## 권장

- 기본값은 그대로 둔다(threshold, 상한 400000, 비율 0.8, 입력 임계치 1000000, 비용 여유 0.5, 최소 호출 3). 근거 수준: 관측은 교체가 늦을 수 있음을 시사하지만(세대당 호출 3, 최대 컨텍스트 중앙값이 상한을 넘음) 비용 정책·낮은 상한의 품질 영향은 관측되지 않았다.
- 비용을 줄이려는 프로젝트는 위 절차로 상한 150000 과 cost 정책을 먼저 비교한다. 비교 결과가 나오면 이 문서와 기본값을 함께 고친다.

## 교체 경계의 한계

- unit 안(같은 unit 의 test-fix 반복 포함)과 활성 native 요청 중에는 교체하지 않는다. 긴 unit 의 컨텍스트 증가는 unit 을 작게 나누고 범위를 좁혀 읽는 것으로 줄인다.
- 마지막 unit 뒤에는 실제 후속 워커 호출이 있을 때만 후속 경계에서 판단한다(다음 호출이 없으면 교체 비용을 만들지 않는다).
- unit 시작 전 경계 재평가는 native 워커에만 있다. claude CLI·codex 워커는 unit 완료 경계를 놓치면(완료 직후 중단 등) 그 경계에서 교체하지 않는다.
