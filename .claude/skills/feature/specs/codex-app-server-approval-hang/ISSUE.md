# 이슈 — codex app-server 클라이언트가 `turn/start` 응답과 함께 도착한 서버 요청을 거절만 하고 interrupt 하지 않아 turn 대기가 끝나지 않는다

- 작성: 2026-12-03 (KST)
- 기준: 원본 저장소 `0fcf368`. 대상 `.claude/skills/feature/scripts/codex-app-server.mjs`, `tests/fake-codex-app-server.mjs`, `tests/run-smokes.sh`, 러너의 targeted test·최종 verify 실행부.
- 상태: ✅ 수정 완료(2026-12-05) — 사용자 지시(2026-12-03)로 `cost-prompt-orchestrator` 와 분리한 별도 피처로 처리했다(goal.md). 외부 리뷰 최종 APPROVE, 전체 무과금 스모크 40/40.
- 재현: 가짜 서버로 승인 요청이 turn ID 확정 전·같은 write·확정 뒤에 오는 사례를 고정하고(R1~R12), 해당 사례 50회 반복에서 정체가 없음을 확인했다. 실모델·실서버 재현은 하지 않았다. 원인 경로는 코드로 확인했고, 실제 장애가 그 경로를 탄 타이밍(아래 3.2)은 여전히 추정이다.

## 1. 현상

피처 `cost-prompt-orchestrator` 의 unit `05-main-reference-range` targeted test(러너 사본의 `test-cmd.sh` = 무과금 스모크 전체, 8개 병렬) 중 `tests/smoke-codex-app-server.sh` 가 사례 T2 통과 직후 멈췄다. CPU 0% 로 1시간 40분 동안 아무 출력도 없었다. 러너는 targeted test 의 종료를 기다리며 같이 멈췄고, 오케스트레이터는 백그라운드 러너의 종료 알림만 기다리고 있어 사용자가 물어볼 때까지 정체를 몰랐다.

## 2. 근거

| 시각(KST) | 사건 | 근거 |
|---|---|---|
| 16:25:12 | unit 05 targeted test 시작 | worktree `.agent-work/live.log` |
| 16:35:16 | targeted test 로그의 마지막 갱신(`PASS tests/smoke-native-worker.sh 506s`) | `.agent-work/units/05-main-reference-range/targeted-test-01.log` 의 수정 시각 |
| 18:06 | 확인: `run-smokes.sh` 의 xargs 아래에 `smoke-codex-app-server.sh` 하나만 남음. 그 아래 `node …/codex-app-server.mjs run .agent-work/.session-t3.codex-turn.json` 과 자식 `node tests/fake-codex-app-server.mjs app-server -c sandbox_mode="read-only" …`, 모두 0% CPU | 프로세스 트리(`ps`) |
| 18:06 | 그 스모크 로그의 마지막 줄 `[SMOKE PASS] T2: …` — 다음 사례 T3 에서 멈춤 | 임시 스모크 로그 `feature-smokes-*/smoke-codex-app-server.sh.log` |
| 18:07 | 러너와 자식 프로세스를 TERM, 같은 명령으로 재실행 | 러너 출력 `exit=143`, run-state `unit 05 targeted test #1` |

같은 스모크는 기준선 전체 실행(214s)과 unit 01~04 의 targeted test 에서 통과했다. 이번 피처는 이 스모크·`codex-app-server.mjs`·가짜 서버를 바꾸지 않았다(`git diff --stat 0fcf368 --` 대상 파일 출력 없음).

## 3. 원인

### 3.1 코드로 확인한 것

- T3(`tests/smoke-codex-app-server.sh:L373-L379`)는 `FAKE_SCENARIO=approval` 로 읽기 전용 호출을 하고, 호출이 실패하며 `turn/interrupt` 가 전송되기를 기대한다. turn 시간 한도를 설정하지 않는다.
- 가짜 서버 `approval` 시나리오(`tests/fake-codex-app-server.mjs:L206-L210`)는 `turn/start` 응답을 쓴 뒤(`:L214` 의 `respond(); events();`) 승인 요청 `item/commandExecution/requestApproval` 을 보내고 대기한다. 클라이언트의 거절 응답은 기록만 하고(`:L218-L224`, accept 일 때만 턴을 끝낸다) `turn/interrupt` 가 와야 턴을 끝낸다(`:L272-L276`). 자체 시간 한도가 없고 stdin EOF 에서만 끝난다.
- 클라이언트(`.claude/skills/feature/scripts/codex-app-server.mjs:L479-L483`)는 서버 요청을 받으면 거절하고, `if (sent && threadId && turnId)` 일 때만 `turn/interrupt` 를 보낸다.
- `turnId` 는 `turn/start` 응답의 `.then` 이 `startRes` 를 채운 뒤 메인 루프에서 정해진다(`:L646-L664`). 응답과 승인 요청이 같은 읽기 묶음으로 처리되면 승인 요청을 처리할 때 `turnId` 가 아직 `null` 이라 interrupt 를 보내지 않는다.
- `turnId` 가 정해진 뒤 미처리 서버 요청 때문에 interrupt 를 다시 보내는 경로가 없다(같은 자리의 interrupt 는 subagent 용 `:L667` 뿐).
- turn 완료 대기 한도 `CODEX_APP_SERVER_TURN_TIMEOUT_SEC` 의 기본값은 `0` = 한도 없음이다(`.claude/skills/feature/config.sh:L68`). 메인 루프는 이벤트로만 풀리는 `await waiter()`(`codex-app-server.mjs:L686`)에서 기다린다.
- 결과: 가짜 서버는 interrupt 를, 클라이언트는 `turn/completed` 를 서로 기다리고, 클라이언트가 가짜 서버의 stdin 을 열어 두므로 둘 다 끝나지 않는다.

### 3.2 추정

- 간헐성은 응답 줄과 승인 요청 줄이 한 번의 `data` 이벤트로 함께 읽히는지에 달렸다고 본다. 8개 병렬 부하에서 읽기가 늦어지면 묶여 읽힐 가능성이 커진다. 묶임 여부는 측정하지 않았다.
- 진짜 app-server 도 `turn/start` 응답 직후 같은 묶음으로 서버 요청을 보내면 실제 검증자·리뷰어 호출이 같은 방식으로 무한 대기할 수 있다(기본 turn 한도 0). 실서버 재현은 하지 않았다.

## 4. 영향

- 런타임: codex app-server 로 라우팅된 역할(검증자·리뷰어·워커·수정자)의 호출이 끝나지 않을 수 있다. 러너는 그 호출을 기다리며 멈추고, 오케스트레이터는 백그라운드 러너의 종료 알림만 기다리면 정체를 알 수 없다.
- 테스트: `tests/run-smokes.sh` 에 사례별 시간 한도가 없다(`run_one`, `:L28-L36`). 러너의 unit targeted test(`.claude/skills/feature/scripts/unit-run.sh:L258`)와 최종 TEST_CMD·LINT_CMD(`.claude/skills/feature/scripts/feature-run.sh:L1114`)에도 시간 한도가 없다. 스모크 하나가 멈추면 파이프라인 전체가 무기한 멈춘다. macOS 에는 `timeout`/`gtimeout` 이 기본으로 없다. 스킬 안의 기존 한도 구현은 `.claude/skills/feature/scripts/fast-check.sh:L364-L395`(프로세스 그룹 + 감시 subshell, FAST_CHECK·UNIT_CHECK·RISK_VERIFY 가 쓴다)다.

## 5. 해결 후보 — 결정 필요

| 후보 | 내용 | 판단할 것 |
|---|---|---|
| A. 원인 수정 | `turnId` 가 정해진 직후, 이미 거절한 서버 요청이 있고 interrupt 를 아직 보내지 않았으면 `turn/interrupt` 를 한 번 보낸다(보냄 여부 기록). 응답과 서버 요청이 같은 묶음으로 오는 가짜 서버 시나리오를 결정론적으로 만들어 회귀 사례로 고정한다 | 필수 후보. 중복 interrupt 방지·기존 `serverRequests` 기록 형식 유지 |
| B. 스모크 사례별 시간 한도 | `tests/run-smokes.sh` 의 `run_one` 에 사례별 한도를 둔다. 방식은 `fast-check.sh` 의 프로세스 그룹 감시를 따른다. 넘으면 `TIMEOUT` 실패와 로그 경로를 낸다 | 한도 값과 사례별 예외(가장 긴 `smoke-native-worker` 약 520s) |
| C. 러너 테스트 실행 시간 한도 | unit targeted test·최종 verify 에 한도를 둔다. 넘으면 실패로 볼지(유료 수정 턴이 불린다), `NEED_USER` 로 멈출지 | 새 설정 도입 여부(기존 설치 호환), 넘었을 때의 상태 전이 |
| D. 오케스트레이터 정체 감시 | 러너를 백그라운드로 돌릴 때 종료 알림만 기다리지 않고, 진행 로그(live.log·targeted test 로그·리뷰 로그)가 일정 시간 안 바뀌면 알리는 감시를 함께 띄운다. 이번 세션은 scratchpad 스크립트(20분)로 적용했다. 절차를 references 에 적는다 | 참조 문서 위치(pitfalls §7 또는 exit-states-resume 의 Phase 1), 한도 값 |
| E. turn 한도 기본값 | `CODEX_APP_SERVER_TURN_TIMEOUT_SEC` 기본값 0(무제한) 유지 여부 | 한도를 두면 긴 정상 turn 이 UNKNOWN 으로 멈출 수 있다 |

## 6. 검증 계획(초안)

- A: 같은 묶음 시나리오에서 interrupt 가 한 번 나가고 호출이 `CODEX_APP_SERVER_REQUEST_DENIED` 로 끝난다. 기존 T3·묶이지 않는 경로는 그대로 통과한다. 반복 실행(예: 50회)에서 정체가 없다.
- B·C: 의도적으로 멈추는 가짜 스모크·테스트 명령으로 한도 초과가 `TIMEOUT` 으로 끝나고 프로세스 그룹이 남지 않는다.
- 유료 실모델 회귀는 사용자 승인 없이 돌리지 않는다.
