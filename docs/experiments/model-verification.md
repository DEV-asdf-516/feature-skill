# backend 검증 이력

각 절은 적힌 날짜와 버전에서 확인한 기록이다. 이후 추가된 기능의 검증 범위나 현재 상태를 뜻하지 않는다. Codex App Server 의 최신 검증 범위는 [codex-app-server.md](../../.claude/skills/feature/references/codex-app-server.md)의 "검증 범위" 절에 있다.

## 2026-11-23: native Agent backend

당시 다섯 역할의 native 인계가 연결돼 있었고 다음 mock 스모크를 통과했다.

- `tests/smoke-native-bridge.sh`: 브리지와 훅 계약. native 디자이너도 이 스모크의 합의 루프 사례(BLOCK → 디자이너 → PASS)가 검증한다.
- `tests/smoke-native-worker.sh`: 워커의 unit 직렬, test-fix, verify worker-fix, 세대 교체, 결과 불확실.
- `tests/smoke-native-pipeline.sh`: 합의 → 워커 → check-fix → 리뷰어 → 수정자 → 종결 리뷰 → DONE 종단. 리뷰 출력 계약 위반, 리뷰어 DOC_GAP → review-gap 워커, 수정자 실행 중 계약 정본·원장·리뷰 JSON 변경과 disposition 파일 위반의 불수용도 본다. 설정은 다섯 역할 전부 native 지만 검증자가 PASS 하므로 디자이너는 호출되지 않는다(실제 호출은 검증자, 워커, 리뷰어, 수정자 넷).
- 다섯 역할을 한 번에 도는 단일 종단 사례는 없다.

- **실모델 검증 범위**(Claude Code 2.1.330, 2026-11-23): 디자이너, 워커, 리뷰어, 수정자의 신규 `Agent` 호출과 `SendMessage` 재개가 Shell 수용까지 확인됐다.
  - 확인 항목: PreToolUse `updatedInput` 적용(프롬프트 해시 일치), agent 정의의 full model ID·effort 적용, 같은 agent id·대화 문맥 유지, 세션 cwd 밖 worktree 읽기·쓰기, SubagentStop 캡처.
  - 검증자·리뷰어를 codex 로 둔 혼합 구성의 작은 피처 종단(DONE)도 확인됐다.
  - 당시 실모델 미검증: 검증자 native, 워커의 test-fix·check-fix·review-gap·verify worker-fix 호출 지점, 세대 교체, `--feature` worktree 모드, 다섯 역할 전부 Claude 인 종단, 그리고 PostToolUse 실행 확인(`DISPATCHING → DISPATCHED`)의 실제 페이로드(mock 과 기존 전사 대조만 했다).
  - 관측된 주의점: `.claude/agents/` 디렉터리가 세션 시작 때 없었으면 세션 재시작이 필요하고, SubagentStop 이 보고 레코드가 전사에 쓰이기 전에 발화할 수 있어 훅이 잠깐 기다리며 다시 읽는다(끝까지 없으면 `NO_REPORT`, 성공으로 받지 않는다).

## 2026-11-24: Codex App Server backend

- 당시 상태: 다섯 역할 모두 같은 두 헬퍼(`run_readonly_json_role` / `run_edit_role`)에서 App Server 로 위임됐고 mock 스모크 두 개를 통과했다.
  - `tests/smoke-codex-app-server.sh`(가짜 App Server 프로세스로 핸드셰이크, 신규/재개, 스키마, 역할 정책, 크래시 재개, 완료 분기, backend 변경, 격리, 사용량; 리뷰어, 검증자, 워커, 수정자, 디자이너를 어댑터 단위로 호출)
  - `tests/smoke-codex-app-server-pipeline.sh`(실제 `feature-run.sh` 로 Codex 검증자·워커(신규 + 같은 thread 재개)·리뷰어(재개) + native 수정자 혼합 종단, 검증자 호출 중 서버 종료의 복구 포함).
  - Codex 디자이너의 합의 루프 한 바퀴는 종단으로 돌리지 않았다(불명으로 끝난 Codex 디자이너·수정자가 다음 검증자·리뷰어로 넘어가지 않는 것은 루프 단위로 확인).
  - 설치된 codex(0.169.1)로는 모델 호출 없이 프로토콜 스키마, `initialize` 프레이밍, `agents.enabled` 키 인식만 확인했다.
- 실제 Codex 모델 호출은 3회다(codex-cli 0.169.1, 2026-11-24: 리뷰어 신규 1 turn + 다른 프로세스에서 같은 thread 재개 1 turn, 워커 신규 1 turn).
  - 읽기 전용 2회에서 `thread/start`·`thread/resume`·`turn/start` 의 실제 응답과 최종 메시지 추출, 세션 수용, `thread/tokenUsage/updated.total` 이 프로세스를 넘어 누적된다는 것(재개 호출의 사용량이 `complete` 로 기록됨)까지 확인됐다.
  - 워커 1회에서 `workspace-write`·승인 없음으로 셸 명령 실행(`commandExecution`), 하위 Agent 금지의 유효 적용 확인(thread 기준 조회 포함), 프롬프트에 모양을 적지 않은 결과가 `outputSchema` 모양대로 온 것, `last` 가 모델 요청 단위라는 것(`context_last_turn` 의 근거)이 확인됐다.

## 2026-11-25: 편집 역할의 훅 게이트

- linked worktree 는 원본 저장소의 프로젝트 신뢰를 물려받고 훅의 신뢰 key 도 원본 경로로 나온다(모델 호출 없이 조회로 관측했고, 원본에서 신뢰한 훅이 worktree 에서 통과하는 것은 아래 실모델 프로브로 확인했다).
- 2026-11-24 의 워커 1회는 이 게이트가 없던 때의 호출이라 훅 기반 보호의 증거가 아니다.
- 가드 스크립트 자체의 우회는 계약 세대를 올려 가며 막았다.
  - 2 세대: `git -C . commit`, 허용 삭제에 섞은 다른 삭제, `apply_patch` 의 Delete File, 입력 해석 실패 시 허용
  - 3 세대(2026-11-25): 허용 접두사 뒤의 변수, 글로브, 중괄호 확장 대상(`.agent-work/$X`), 프로젝트 밖으로의 이동(`mv`, `apply_patch` 의 Move to. 프로젝트 안의 이름 바꾸기는 허용, `git mv` 는 index 조작으로 차단), 심볼릭 링크를 거친 삭제, `.codex/`(가드·훅 정의)를 대상으로 한 `apply_patch`.
  - 무과금 회귀 `tests/smoke-worker-guard.sh` 가 본다.
  - 게이트는 옛 세대 가드를 거르고, 세대 줄만 붙인 가드는 파일 지문(sha256)을 검토된 지문과 대조해 거른다(`script_unreviewed`). 검토된 지문은 배포본의 지문 또는 사용자가 `CODEX_APP_GUARD_REVIEWED_SHA256` 에 등록한 지문이다.
  - 게이트는 가드 스크립트를 실행하지 않는다(신뢰 확인 전·sandbox 밖 실행은 2026-11-25 외부 리뷰 P1 로 제거).
  - 훅 정의는 명령이 글자 그대로 같고 matcher 가 없어야 통과다(`command_mismatch`, `matcher_scoped`).
  - 가드 파일 자체는 codex `workspace-write` sandbox 가 `.codex/` 쓰기를 거부하는 것(모델 호출 없이 셸 경로만 확인)과 turn 전후 지문 대조(`CODEX_APP_SERVER_HOOK_FILES_CHANGED`: 사후 탐지)가 맡는다.
- 실모델 프로브(`guard` 모드) 2회(2026-11-25)로 신뢰된 훅이 실제 turn 에서 셸의 삭제·`git add` 와 `apply_patch` 의 Delete File, 프로젝트 밖 Move to, `.codex/` 수정을 거부하는 것(2차 실행: `hook/completed` 의 `blocked` 5건으로 금지 호출 다섯 개 전부, 파일·index·가드 불변)과 원본에서 신뢰한 훅이 linked worktree 에서 `trusted` 로 통과하는 것을 확인했다(1차는 Move to 지시가 patch 파서에서 먼저 거부돼 4건이었고, 지시를 고친 2차에서 확인했다).
- **당시 실모델 미검증**: 스키마에 어긋나는 출력을 서버가 막는지, 수정자·디자이너, 워커의 재개 turn, 셸 `mv` 에 대한 훅 차단, reconcile 조회, 불명 상태 복구.
