# native 워커 세션 교체 상한의 비용 비교 실험

현재 native 워커의 기본 절대 상한은 240,000 토큰이다. 최초 200,000 토큰은 실제 세션의 재생 결과를 근거로 선택했고, 이후 사용자 결정으로 240,000 토큰으로 조정했다. 아래 표는 당시 재생 결과이며 240,000 토큰의 별도 실측값은 없다. 같은 다중 unit 과제를 상한별로 다시 실행한 실측값은 없다.

## 2026-12-26 전사 재생

2026-11-26 14:18부터 2026-12-26 14:18 직전까지(KST) Claude native 워커 인계 598건을 전사에 연결했다. API 요청 12,294건의 본 모델 토큰은 3,372,665,330개였다. 이 중 3,217,266,248개가 캐시 읽기다. 보조 모델 사용량은 이 분모에서 제외했다.

기존 세션 175개 안에서 서로 다른 unit 으로 진입하는 경계 279개만 비교했다. 기존 세션 교체는 유지했고, unit 을 특정할 수 없는 인계 36건은 새 경계를 만들지 않았다. 직전 문맥이 상한에 이르면 다음 unit 의 시작 문맥을 새 세션의 첫 관측값으로 바꿨다. 이후 요청 순서, 출력과 문맥 증가량은 고정했다. 추정한 이전 문맥보다 실제 문맥이 작아지면 공제를 중지했다.

| 절대 상한 | 중앙값 가정의 추가 교체 | 중앙값 | 재탐색 | 재탐색 증가 |
|---|---:|---:|---:|---:|
| 150,000 | 144 | 34.30% | 27.66% | 23.23% |
| 200,000 | 110 | 29.54% | 24.48% | 20.73% |
| 250,000 | 94 | 23.92% | 19.36% | 16.29% |
| 300,000 | 62 | 16.47% | 13.72% | 11.96% |
| 360,000 | 27 | 7.82% | 6.66% | 5.85% |
| 400,000 | 3 | 1.51% | 1.32% | 1.20% |

비율은 관측한 워커 토큰 대비 예상 감소분이다. 첫 문맥을 중앙값 43,814개로 놓은 경우와 90백분위 73,103개에서 재탐색 입력 2만 개·요청 2회 또는 입력 5만 개·요청 4회를 더한 경우다. 20만에서 15만으로 더 내리면 중앙값 가정에서 34번을 추가 교체해 4.76%p를 더 줄인다. 재탐색 비용과 handoff 후 품질이 불확실해 당시에는 20만을 선택했다. 프로젝트의 명시 값은 보존한다. 실제 절감 시간, 청구액, 리뷰 품질은 이 계산으로 판정하지 않는다.

### 재현

소스 저장소에서 Python 3.11 이상으로 실행한다. 상위 경로의 Git 저장소와 연결된 worktree 아래의 실행 기록 및 로컬 Claude Code 전사를 읽는다. 전사 원문은 출력하지 않는다. 작업 중인 피처의 변경, 전사 삭제, Git 객체 정리에 따라 과거 관측이 달라질 수 있다.

```bash
start=2026-11-26T14:18:00+09:00
end=2026-12-26T14:18:00+09:00
python3 -B tools/feature_runs.py .. --start "$start" --end "$end"
python3 -B tools/feature_sessions.py --projects .. --start "$start" --end "$end"
python3 -B tools/feature_replay.py .. --start "$start" --end "$end"
python3 -B tools/feature_replay.py .. --start "$start" --end "$end" --cap 360000 --cap 200000
python3 -B tools/benchmark_scope.py .. --baseline f8e0e70848441bd9372513c246384b5e36e081fe --start "$start" --end "$end"
python3 -B -m unittest discover -s tests -p 'test_feature_*.py'
```

- `feature_runs`는 main 경로·피처 id·생성 시각으로 재시도 사본을 합친다. `core_s`는 RUNNING과 native dispatch부터 결과 준비까지의 합집합이다. 다른 구간(문서 작성·질문·미확정 대기·최종 반영 등)은 분리한다. 기록이 끝나면 추정해 채우지 않는다. PostToolUse보다 먼저 캡처되어 소비된 전경 Agent는 dispatch_attempt.at부터 result_ready_at까지를 사용한다. `targeted_repetition`과 `fast_repetition`에서 인자 반복, 동일 tree까지 확인된 반복, 누락을 나눈다. 동일 tree만으로는 환경이 같음을 보장할 수 없다. `finalize_command_s`는 부모의 마지막 해당 도구 호출부터 반영 완료까지의 근사치다.
- `feature_sessions`는 대화형 부모와 그 자식의 세션 전체 사용량을 센다. `parent_requests`는 부모의 고유 메시지 수, `parent_tokens_per_request`는 그 세션의 부모 토큰을 메시지 수로 나눈 값이다. 짝별 비율의 중앙값은 각각 해석한다. 중앙값끼리 곱해 전체 배율을 추정하지 않는다. 비교군은 자동화 흔적이 없는 편집 세션이다. 레포·부모 주 모델·성공한 파일 도구 편집 경로 수가 모두 같으면 비교한다. 셸 편집이나 작업 난도는 보정하지 못한다.
- `feature_sessions`의 `wide_requests`는 본 모델의 최대 입력이 40만 이상인 부모 요청 횟수다. `large_short_requests`는 최대 입력 20만 이상, 합산 출력 500 이하인 요청 횟수다. 두 집단은 겹칠 수 있다. `*_tokens`는 해당 요청의 보조 모델까지 합친 관측 토큰이다. 입력 크기를 복원하지 못한 요청은 `context_unknown`에 별도로 센다. 창 조절은 [부모 세션 조기 압축](../telemetry.md#부모-세션-조기-압축선택)을 참조한다.
- `feature_runs`의 `verification_work`는 최종 검사의 시간과 실패·시간 초과 등 미통과 시간을 분리한다. `after_pass`는 앞선 통과와 tree가 같은 실행 수다. tree가 없는 행은 판정에서 제외하고 누락 건수로 남긴다. 같은 명령·외부 입력·권한을 증명하지 않는다.
- `feature_replay`는 위 문맥 실험을 재현한다. `--cap`을 반복해 지정하면 해당 상한만 비교한다. 관측 당시 상한이 섞여 있으므로 40만 재생도 추가 교체가 발생할 수 있다.
- `benchmark_scope`는 지정한 Git 리비전의 셸 함수를 실행한다. 신뢰하는 리비전만 사용한다. 보관된 Git tree 쌍의 변경 범위 판정과 승인 지문을 비교한다. 스냅샷 생성 시간은 제외한다.

## 보관된 실행 기록의 관측 (2026-12-14, 이 머신의 `.agent-work`·archive 의 usage.jsonl·worker-session.json·native 전사)

- 교체 기록 49건(unit 경계 42, 후속 경계 7)의 사유는 전부 `native_absolute_cap` 이다. `WORKER_SESSION_ROTATE_POLICY=cost` 로 돈 실행과 `worker-rotation-decisions.jsonl` 은 없다.
- native 워커 세대 87개: 세대당 호출 중앙값 3, 첫 요청 컨텍스트(`context_first_turn`) 중앙값 약 41k 토큰, 세대 최대 컨텍스트 중앙값 약 442k 토큰. native 행의 `context_window` 는 관측되지 않아 비율 기준은 쓰이지 않고 400k 상한이 실제 교체 조건이다.
- 비용 식을 다시 계산할 수 있는 입력(`context_first_turn` 등)이 있는 usage 파일은 14개뿐이다.
- native 워커 전사 91개의 도구 출력: 범위 `sed` 24%, `Read` 통읽기 18%, `cat` 13%, 테스트 실행 12%, `grep` 7%(도구 출력 바이트 기준). 이미지 외에 한 번에 큰 출력은 드물고 중간 크기 읽기가 여러 번 쌓인다.
- 한계: 바이트는 토큰이 아니고 추정 비용은 API 표준 요금 환산이다. 품질(규칙 준수·리뷰 지적·완료율) 비교는 이 관측으로 할 수 없다.

## 비교 군

- 종전 설정(threshold 정책, native 상한 400000)
- 현재 설정(threshold 정책, native 상한 240000) 및 최초 개선 상한 200000
- 상한 150000
- `WORKER_SESSION_ROTATE_POLICY=cost`(상한 400000)
- 상한 150000 + cost
- 필요하면 상한 300000·600000 을 더한다. `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0` 은 절대 상한만 끈 판정이라 기존 정책 군이 아니다.

## 절차

- 지정 방법: native 요청마다 러너가 다시 실행되므로, 환경 변수로 줄 때는 매 실행 명령에 붙인다(예: `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=150000 bash .claude/skills/feature/scripts/feature-run.sh …`). 빠뜨린 실행은 기본값으로 판단한다. 프로젝트 `config.sh` 의 명시 값을 덮어쓰지 않는다.
- 같은 조건: 군 사이에 워커·리뷰어·수정자 모델과 effort, backend, 기준 코드(같은 커밋에서 시작하는 새 worktree), 같은 구현 계약과 implementation units 를 그대로 둔다. 군마다 새 피처 실행으로 시작한다.
- 비교 지표 위치: `post-run-report.json` 의 `cost_summary`(`by_role`, `fixer`, `reviewer`, `worker_fix_turns`, `role_prompt_delivery.*.blocks_by_kind`, `tool_output`), `worker_sessions`(세대별 호출, `context_peak_max`, 압축 횟수, `rotations`), `verification_summary`, 비용 정책이면 `worker-rotation-decisions.jsonl`(경계마다 실제 결과 한 줄 — 교체는 세대를 올린 뒤에만 rotate, 뒤 검사로 막히면 keep 과 `rotation_prevented: …`).
- 판정 기준: Worker 비용만 줄고 Reviewer·Fixer 비용(또는 리뷰 이슈·수정 턴)이 늘면 절감으로 보지 않는다. 새 세션의 첫 요청 컨텍스트·캐시 쓰기·재탐색·남은 작업·실행 시간·완료율까지 함께 본다. 캐시 읽기만 줄고 총비용이나 품질이 나빠지는 설정은 채택하지 않는다.
- 유료 실행: 실험은 실제 모델을 부르므로 사용자가 승인한 뒤에만 실행한다.

## 적용과 복구

변경된 런타임의 새 피처에서 관찰한다. 재탐색, 수정 턴, 리뷰 지적 또는 총비용이 악화되면 프로젝트의 `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=400000` 으로 종전 기준을 선택할 수 있다. 이미 결속된 공용 런타임 버전은 변경되지 않는다.

## 교체 경계의 한계

- unit 안(같은 unit 의 test-fix 반복 포함)과 활성 native 요청 중에는 교체하지 않는다. 긴 unit 의 컨텍스트 증가는 unit 을 작게 나누고 범위를 좁혀 읽는 것으로 줄인다.
- 마지막 unit 뒤에는 실제 후속 워커 호출이 있을 때만 후속 경계에서 판단한다(다음 호출이 없으면 교체 비용을 만들지 않는다).
- unit 시작 전 경계 재평가는 native 워커에만 있다. claude CLI·codex 워커는 unit 완료 경계를 놓치면(완료 직후 중단 등) 그 경계에서 교체하지 않는다.
