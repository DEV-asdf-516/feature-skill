# native Agent 인계 — exit 42 `NATIVE_AGENT_REQUIRED` / `NATIVE_RESULT_REJECTED`

프로젝트 설정 `config.sh` 의 `CLAUDE_BACKEND="native"` 일 때, 모델 ID 가 `claude*` 인 역할은 `claude -p` 가 아니라 **이 대화형 세션의 네이티브 Agent** 로 실행된다. 역할이 아니라 모델이 정한다(`gpt-*`/`o*`/`codex*` 는 종전대로 codex CLI). Shell 은 Agent 도구를 직접 부를 수 없으므로 러너가 요청을 발행하고 **exit 42** 로 돌아온다. 이 문서는 그때 오케스트레이터가 하는 일의 전부다.

구현(`<skill_dir>` 기준): `scripts/native-agent-bridge.sh`(요청·검증·수용), 훅 `feature_native_agent.sh`(dispatch 검증·프롬프트 주입·실행 확인·원문 캡처), `scripts/native-continuation.sh`(결과 준비 뒤 자동 재개), 훅 `feature_native_wake.sh`·`feature_continuation_notice.sh`(재개 결과 전달), `agents/feature-<역할>.md`(정의 템플릿).

**훅 위임(공용 런타임).** `.claude/settings.json` 에 등록된 훅 경로에는 작은 위임 파일이 있고, 훅의 구현은 버전 디렉터리의 `hooks/`·`scripts/hooks/` 에 있다. 위임 파일은 이벤트를 `feature-skill hook` 에 넘기고, 그 명령이 이벤트에 적힌 요청 경로·전사의 요청 줄·이어가기 기록·결과 블록의 worktree 로 피처를 찾아 **그 피처가 결속된 버전의 훅**을 실행한다. 최근 요청 같은 시점으로 추측하지 않는다.
- 그래서 런타임을 업데이트해도 위임 파일과 훅 등록은 바뀌지 않고, 버전이 다른 피처를 한 세션에서 섞어 진행해도 각자 자기 버전이 처리한다.
- 요청의 버전을 정하지 못하면 dispatch 는 거부되고 요청은 `PREPARED` 그대로다. 그 밖의 이벤트는 요청 상태를 바꾸지 않고 `hook-trace.jsonl` 에 `RUNTIME_UNRESOLVED` 한 줄과 메시지 하나를 남긴다. 메시지의 코드(`RUNTIME_BINDING_*`·`RUNTIME_VERSION_*`)대로 `references/exit-states-resume.md` 의 절을 따른다.
- 공용 런타임이 없는 기기에서는 피처 dispatch 만 거부하고 나머지 이벤트는 조용히 지나간다.
- 프로젝트 사본에서는 `.claude/hooks/` 의 파일이 훅 구현 자체다.

## 정상 왕복 — exit 42 `NATIVE_AGENT_REQUIRED`

### 반복 절차 (exit 42 를 받을 때마다)

1. 러너 출력의 `[NATIVE_AGENT_REQUIRED]` 블록(같은 내용이 worktree 의 `.agent-work/native-agent/pending.json` → `request_path` 파일에 있다)을 읽는다.
2. 요청 `state` 에 따라 **한 가지만** 한다.
   - `PREPARED` + `session_intent: NEW` → `Agent` 도구를 **정확히 한 번** 호출한다. `subagent_type` = 요청의 `agent_definition`, `prompt` = 요청의 `dispatch_line` **한 줄 그대로**.
   - `PREPARED` + `session_intent: RESUME` → `SendMessage` 도구를 **정확히 한 번** 호출한다. `to` = 요청의 `resume_agent_id`, `message` = `dispatch_line` 한 줄 그대로. 새 `Agent` 로 대신 열지 않는다.
   - `DISPATCHING` → dispatch 를 시도했지만 실행이 확인되지 않았다(아래 "dispatch 상태"). **다시 호출하지 않는다** — 훅이 같은 요청의 두 번째 호출을 거부한다. 도구 호출이 오류로 돌아왔으면 같은 명령을 재실행해 러너의 판정을 받는다.
   - `DISPATCHED` → 실행이 확인됐다. 다시 호출하지 않는다.
   - `RESULT_READY` → 아무것도 호출하지 않는다.
3. 결과가 준비되면(`RESULT_READY`) **러너가 스스로 재개한다**(아래 "자동 재개"). 진행은 자동 재개가 소유한다 — 메인은 같은 `feature-run.sh` 명령을 다시 실행하지 않는다(hand-back·완료 알림을 본 뒤에도 같다). 재개 결과는 `[FEATURE-CONTINUATION]` 알림 또는 `[FEATURE-ENVELOPE v1]` envelope 으로 온다 — `NEXT_NATIVE` envelope 이 dispatch 안내를 담고 있으면 그 한 줄을 2번처럼 보낸다(이 문서를 다시 읽지 않는다). 보내지 말라는 envelope·그 밖의 종료면 envelope 의 다음 행동과 SKILL.md 의 표를 따른다.
   - 진행 상태를 보려면 읽기 전용 명령 `bash <skill_dir>/scripts/native-continuation.sh status --dir <worktree>/.agent-work/native-agent` 만 쓴다(러너를 띄우지 않는다). 같은 명령의 재실행은 알림이 수동 모드·감시자 시작 불가 또는 상실(`NATIVE_CONTINUATION_UNAVAILABLE`·`SUPERVISOR_LOST`)·dispatch 거부·소유 세션 종료(`OWNER_SESSION_GONE`)·대기 상한 초과(`NATIVE_WAIT_TIMEOUT`)를 알릴 때만 맞다. 재개 러너가 락을 쥐고 있을 때 재실행하면 러너가 거부하며 그 자동 재개 요청 id 와 위 상태 명령을 알린다(종료 코드는 그대로 1).
   - hand-back 텍스트는 결과의 근거가 아니다 — 러너가 읽는 것은 훅이 캡처한 원문뿐이다. 도구 호출 자체가 **오류·거부**로 돌아오면(다른 훅의 거부 포함) 다시 보내지 않고 바로 같은 명령을 재실행한다 — 러너가 그 호출의 거부 여부를 판정한다(아래 "dispatch 상태").
4. 러너 출력에 `[주의] … 자동 재개 감시가 없는 실행` 이 있으면(`FEATURE_NATIVE_CONTINUATION=manual`·하위 루프 단독 실행) Agent 가 끝난 뒤 같은 `feature-run.sh` 명령을 재실행한다. 완료 알림은 쉬고 있는 메인 세션을 깨우지 않고 다음 사용자 메시지에 붙어 올 수 있으므로 알림을 기다리지 않는다 — dispatch 와 같은 응답에서 요청 state 가 `RESULT_READY` 가 되기를 기다렸다 끝나는 대기 스크립트를 Bash 백그라운드로 띄우고, 그 종료로 다시 불렸을 때 재실행한다.

- **재실행 pass 의 전달 결정**: 워커·리뷰어의 블록 생략 계획(전달 기록 — `scripts/lib/state/delivery-record.sh`)은 요청을 발행할 때 한 번만 정하고 요청 pre-state 에 저장한다(워커 `delivery`, 리뷰어 `delivery_plan`). 재실행 pass 는 그 값으로 발행 때와 같은 payload 를 만들고 기록·사본을 다시 보지 않는다 — 그 사이 기록이나 사본이 사라져도 같다. 발행 기록이 없는 블록은 수용 때 세션 항목에 올리지 않는다. 저장된 계획이 없는 리뷰어 요청은 호출 전 상태 없음으로 멈춘다(payload 지문 대조 `NATIVE_PROMPT_HASH_MISMATCH` 는 그대로다).

### 자동 재개 — 결과 준비 뒤 재개는 런타임이 소유한다

- 전경 Agent가 끝나고 `SubagentStop`이 먼저 결과를 저장했으면, 구현 검증자·워커·수정자의 `PostToolUse`가 최대 16초 동안 같은 감시 세대의 다음 요청을 확인한다. 준비된 NEXT_NATIVE가 있을 때만 [Claude Code의 additionalContext](https://code.claude.com/docs/en/hooks#posttooluse)로 같은 envelope을 전달한다. 훅은 모델을 호출하지 않는다. 새 알림을 기다리느라 이미 받은 유효한 dispatch를 미루지 않는다.
- `<id>.<generation>.foreground` 디렉터리는 전달을 시도한 표시다. 비동기 훅은 다음 요청의 소유 세션과 실제 도구 호출 기록이 확인될 때만 두 번째 깨우기를 생략한다. 확인할 수 없으면 최대 7초 뒤 원래 경로로 알린다. 같은 요청 ID는 여전히 한 번만 전달한다. 경고·거부·세대 변경·수동 모드의 절차는 그대로다.
- 기본 2초 확인 주기 안에서는 캡처 생성, 재개 프로세스 종료, 감시 잠금 해제를 가볍게 감지해 일찍 깨어난다. 이 신호만으로 결과를 승인하거나 요청을 보내지 않는다. 상태와 세대를 다시 검사한다.
- 최상위 러너는 exit 42 로 나가기 전, dispatch 안내를 출력하기 **전에** 요청마다 감시자(`scripts/native-continuation.sh start`)를 띄우고 시작 확인을 받는다. 기록: `.agent-work/native-agent/continuation/<request_id>.json`(phase `STARTING → WAIT_NATIVE → RESUMING → TERMINAL|STOPPED`, heartbeat, 진단, 재개 결과), `.events.jsonl`(전이), `.runner.log`(재개한 러너 출력). 감시 기록은 감시자만 쓴다 — 훅의 전달 흔적은 `<id>.wake.json`·`<id>.notice.json`(세대별)에 따로 남는다. 원본 저장소 `.agent-work/native-continuations/` 의 기록 경로 색인은 감시자를 띄우기 전에, 기존 감시자를 재사용할 때도 쓴다(색인 실패 = 시작 실패, 색인 없는 감시자 없음).
- 감시자는 요청 파일의 영속 state 만 본다(이벤트·알림이 아니다). 감시가 늦게 시작해 `RESULT_READY` 가 먼저 있어도 첫 확인에서 재개한다. `RESULT_READY` 를 보면 러너 락이 풀리기를 기다린 뒤 state 를 다시 확인하고, 같은 피처의 일반 재개 명령(`feature-run.sh [--feature <id>] [--branch <b>] [--worktree <절대 경로>]` — 처음 실행의 피처·브랜치·worktree 그대로, `--new`·`--finalize`·`--review-resolution` 등 의미를 바꾸는 옵션 없음, 인자는 기록의 JSON 배열)을 **한 번** 실행한다. 재개한 러너가 다시 exit 42 면 그 러너가 다음 요청의 감시자를 띄운다(`NEXT_NATIVE`). 같은 요청 그대로 42 면 반복하지 않고 `RESUME_NO_PROGRESS` 로 멈춘다.
- 다른 실행(수동 재실행)이 먼저 소비하면 `CONSUMED_ELSEWHERE` 로 끝난다. 락 경합, 그리고 락을 잡은 직후 pending 이 재개 대상 요청(`RESULT_READY`)이 아닌 경우를 러너가 75 로 알리고(감시자가 띄운 실행만, 아무것도 하지 않음) 감시자가 state 를 다시 본다 — 동시 러너·이중 소비가 없다.
- 유한 처리(기본값, 환경 변수로 조정, 모두 유한): 확인 주기 2s(`FEATURE_CONTINUATION_POLL_SEC`, 최대 5), 시작 확인 10s, `PREPARED`·`DISPATCHING` 이 60s 넘게 머물면 진단만 기록(`DISPATCH_NOT_STARTED`/`DISPATCH_UNCONFIRMED` — 재전송 없음), 캡처는 있는데 state 가 30s 넘게 오르지 않으면 `CAPTURE_STATE_INCONSISTENT` 로 멈춤(자동 수용 없음), 러너 락 대기 300s, native 대기 상한 3600s(`FEATURE_NATIVE_WAIT_MAX_SEC`, 6시간이면 21600 → `NATIVE_WAIT_TIMEOUT` — Agent 실패로 보지 않고 요청 보존). 메인 Claude Code 프로세스(`CLAUDE_PID`)가 끝나면 `OWNER_SESSION_GONE`, `native-continuation.sh cancel --dir <native-agent> <id>` 면 `CANCELLED` — 세션 종료·취소를 진행 의사로 보지 않는다. 둘 다 대기 중·러너 락 대기 중·재개 러너를 띄우기 직전에 확인한다. 이미 뜬 재개 러너는 취소로 멈추지 않는다(cancel 이 pid 와 함께 알리고, 멈추려면 사용자 확인 뒤 그 프로세스를 직접 종료한다). 취소된 요청(이번 감시 세대의 `<id>.cancel` 또는 `STOPPED/CANCELLED`)의 dispatch 는 PreToolUse 가 거부한다(`hook-trace.jsonl` 의 `DISPATCH_AFTER_CANCEL_BLOCKED`, 요청은 `PREPARED` 그대로) — 압축 복구 projection 도 dispatch·재실행 대신 사용자 보고를 안내하고, 사용자가 이어 가라고 하면 감시자가 멈춘 뒤 같은 러너 명령을 재실행해 새 세대를 연다.
- 전달: `PostToolUse(Agent|SendMessage)` 의 async·`asyncRewake` 훅(`feature_native_wake.sh`, 배포 timeout 43200)이 그 요청의 감시 결과를 기다렸다가 exit 2 로 메인 세션을 깨운다(전달 형식은 아래 envelope). exit 2 는 전달 시도일 뿐 확인이 아니다 — 다음 사용자 입력·세션 시작 때 `feature_continuation_notice.sh` 가 세대마다 한 번 알린다(깨우기를 시도했으면 그 사실을 함께 적는다). 건너뛰는 것은 처리가 확인된 경우뿐이다: `NEXT_NATIVE` 이고 다음 요청이 `PREPARED` 를 벗어났다, 또는 `NEED_USER`·`NEED_DOCS`·`RUNNER_EXIT_0` 뒤 run-state 가 재개 종료 뒤에 갱신됐다(다른 러너 실행이 처리). 감시자가 사라진 경우(heartbeat 30s 정지 + 프로세스 없음 → `SUPERVISOR_LOST`)도 같은 훅이 알린다. 살아 있는 다른 메인 세션의 요청은 알리지 않는다.
- 깨우기 대기 예산(`scripts/native-wake-budget.sh`): 감시를 시작할 때 `워커 대기 + 락 대기 + 재개 결과 대기(FEATURE_CONTINUATION_RESUME_WAIT_SEC, 기본 7200) + 여유 120` 을 그 세대의 기록 `limits`(`wake_budget_sec`, `wake_deadline_epoch`)에 확정하고, 훅은 환경 변수가 아니라 이 기록으로 마감을 정한다. 기본 11220s, 워커 대기 21600 이면 29220s. 재개 결과 대기는 결과 전달을 기다리는 시간이며 러너·테스트·backend 의 실행을 제한하지 않는다.
  - 시작 전 검증: `Agent`·`SendMessage` 각각의 유효한 훅 등록 중 가장 짧은 timeout 이 `예산 + 30` 이상이 아니면 감시자를 띄우지 않고 dispatch 전에 멈춘다(`WAKE_BUDGET_CONFLICT` / 등록이 없거나 유효하지 않으면 `DELIVERY_HOOKS_MISSING` → `NATIVE_CONTINUATION_UNAVAILABLE`). 프로젝트·로컬·사용자(`CLAUDE_CONFIG_DIR`)·관리 설정 파일을 본다. 조건(`if`)이 붙었거나 해석할 수 없는 matcher·command, 동기 등록, 구버전 훅은 유효로 세지 않는다. command 는 셸이 훅 파일 하나로 해석하는 형태(`[bash ]경로`)만 받는다 — 프로젝트 경로에 공백이 있으면 `"$CLAUDE_PROJECT_DIR"/…` 처럼 따옴표가 있어야 한다. 다음 입력 알림(`UserPromptSubmit` 의 `feature_continuation_notice.sh`)도 같은 검사를 받고, 일반 텍스트를 내므로 동기 등록이어야 한다(`async` 훅의 일반 텍스트는 세션에 전달되지 않는다). `--settings` 인자, MDM·서버 관리 설정, 플러그인 훅은 보지 못한다.
  - 감시자를 재사용하면 새 환경 변수가 아니라 살아 있는 세대의 예산으로 검증한다. 새 예산을 쓰려면 `cancel` 뒤 같은 러너 명령을 다시 실행한다.
  - 배포 timeout 43200 에서 쓸 수 있는 최대 워커 대기는 다른 값이 기본일 때 35550s 다. 더 길게 쓰려면 두 훅의 timeout 을 함께 올린다(검사 상한 2147483s).
  - 예산을 넘기면 훅이 외부 timeout 전에 `WAKE_TIMEOUT`(phase, 세대, 마감 근거, 후속 대기 명령)으로 메인을 깨운다. 워커 실패가 아니다 — 감시자·러너는 계속 돌고, 재전송·재dispatch·재실행하지 않는다. 메인은 안내된 후속 대기 명령(공용 런타임은 `feature-skill wait <기록> <세대>` — 기록의 요청이 결속된 버전을 검증한 뒤 그 버전의 훅으로 기다린다. 프로젝트 사본은 `feature_native_wake.sh --wait <기록> <세대>`)을 Bash `run_in_background: true` 로 한 번 띄운다. 이 대기에는 훅 timeout 이 없고, 끝나면 Claude Code 의 백그라운드 완료 알림이 유휴 세션을 깨운다. 요청마다 하나만 등록되고 다른 세션·다른 세대는 거부한다.
  - 이미 dispatch 된 요청을 새 세대가 감시하면(대기 상한·취소 뒤 재실행) 깨울 훅이 없다. 러너가 `[후속 대기 필요]` 와 같은 명령을 낸다(결과 블록의 detail 에도 있다).
  - 훅이 기다리는 동안 세대가 바뀌면 새 세대를 이어 기다린다. 단 그 훅의 외부 timeout 은 뜰 때 정해지므로 훅의 수명은 늘리지 않는다: 처음 읽은 세대의 예산과, 훅이 시작할 때 설정 파일의 timeout − 30 중 짧은 쪽이다(하나라도 알 수 없으면 4000s 이내). 기록의 `hook_timeout_sec` 는 감시를 시작한 때의 값이라 길이로 쓰지 않고, 그 세대가 dispatch 전 확인을 거쳤는지(값이 있는지)만 본다 — Claude Code 는 고친 설정을 재시작 없이 다음 훅부터 적용한다. 수명이 먼저 끝나면 새 세대의 후속 대기 명령을 담은 `WAKE_TIMEOUT` 을 낸다.
  - `FEATURE_WAKE_MAX_SEC` 는 훅의 대기를 앞당기기만 한다(0 이상의 정수). 러너에서 보이면 예산보다 짧은 값을 시작 전에 거부하고, 훅에만 준 값은 끝날 때 그 사실을 적는다. 후속 대기에는 적용하지 않는다.
  - 이전 버전 기록(version 1, 예산 필드 없음)은 그 버전의 계약대로 훅 시작 뒤 4000s 까지 기다린 뒤 `WAKE_TIMEOUT` 을 낸다. 예산을 읽을 수 없는 기록은 기본값으로 기다리지 않고 사유를 바로 알린다.
- envelope(`FEATURE_DELIVERY_MODE=envelope` 기본): 두 훅이 `scripts/native-envelope.sh render` 로 같은 기록에서 같은 텍스트를 만든다. 헤더 `[FEATURE-ENVELOPE v1] id=<request_id>:<generation>:<outcome> feature=<id> worktree=<경로>`. `NEXT_NATIVE` 는 다음 요청이 `PREPARED`·pending 이 가리킴·소유 세션이 비었거나 이 세션·agent 정의 경고 없음일 때만 다음 요청 값과 러너 exit 42 출력과 바이트 동일한 dispatch 안내를 싣고 러너 로그는 싣지 않는다. 아니면 보내지 말라고 하고 관측값과 이 문서를 가리킨다. `NEED_USER`·`NEED_DOCS`는 상태·사유와 `[NEXT ACTION]`을 싣는다. 질문은 미답 목록만 전달한다. `RUNNER_EXIT_0`은 종료 상태를 전달한다. 오류·중단·`SUPERVISOR_LOST`·대기 상한(`WAKE_TIMEOUT`)은 러너 출력 끝 `FEATURE_ENVELOPE_DIAG_LINES`(기본 40)줄을 진단으로 붙인다. 원문 로그는 기록의 경로에 그대로 있다. `legacy` 는 종전 문구(끝 40줄 포함)다. Claude Code 자체의 작업 완료 알림은 프로젝트 훅으로 끌 수 없다(플랫폼 한계).
  예외는 재개 요청·세대·소유 세션·worktree·종료 상태가 일치하고 `run-state.json`과 `last-result.json`의 행동이 같을 때만 같은 `[NEXT ACTION]`을 전달한다. 일치하지 않으면 `REPORT_AND_STOP`으로 멈춘다. 이전 질문에 답을 붙이거나 같은 명령을 자동으로 반복하지 않는다.
- envelope 헤더와 비용 귀속: 부모 요청을 피처에 귀속하는 헤더는 실제 전달 레코드(`UserPromptSubmit` 훅 첨부, 작업 완료 알림, 출처 없는 `isMeta` 전달)의 줄 머리에 있고 `feature`·`worktree`·`request_id` 가 이 저장소의 피처 기록과 모두 맞는 것뿐이다. 이 문서의 예시, 사용자 인용, 도구 결과에 복사된 헤더는 근거가 아니다(`references/pipeline-contracts.md`).
- 감시·전달은 모델을 부르지 않는다. 다음 요청의 `Agent`/`SendMessage` 는 여전히 메인 세션이 보낸다(Shell 이 대신하지 않는다).

### dispatch 상태 — `DISPATCHING` 은 실행의 증거가 아니다

`PREPARED → DISPATCHING → DISPATCHED → RESULT_READY → CONSUMED`. 전이는 훅과 러너만 쓴다.

| 전이 | 누가 | 조건 |
|---|---|---|
| `PREPARED → DISPATCHING` | PreToolUse | 요청 검증·프롬프트 주입 통과. 시도(`dispatch_attempt`: `tool_use_id`·메인 세션·도구·전사 경로)만 기록한다. PreToolUse 훅들은 병렬로 돌고 하나라도 거부하면 도구가 실행되지 않으므로, 이 훅의 allow 로는 실행됐다고 보지 않는다 |
| `DISPATCHING → DISPATCHED` | PostToolUse | 같은 `tool_use_id`·메인 세션·도구의 **실행 성공** 응답. `Agent` 는 `status: async_launched` + `agentId`, `SendMessage` 는 `success: true` + `resumedAgentId` 가 요청의 `resume_agent_id` 와 같을 때(`success` 만으로는 재개의 증거가 아니다). 그 밖의 응답은 형태만 기록하고 상태는 그대로다 |
| `DISPATCHING`·`DISPATCHED` → `RESULT_READY` | SubagentStop | 전사 결속 통과(요청을 dispatch 한 메인 세션, 요청의 Agent 종류, 전사의 agent id, 재개면 `resume_agent_id`, PostToolUse 가 결속한 agent id). SubagentStop 은 PostToolUse 보다 먼저 올 수 있다. SubagentStop 은 Agent 의 턴 종료일 뿐 작업 완료의 증거가 아니다 — 보고가 `SubagentHandback` 이 아닌데 그 Agent 가 인계 뒤 띄운 백그라운드 Bash 명령(`run_in_background`·오래 걸린 명령의 자동 이동)의 종결 알림이 전사에 아직 없으면(`STOP_BACKGROUND_PENDING`), 또는 모두 종결됐지만 마지막 종결 알림 뒤의 새 보고가 아직 기록되지 않았으면(`STOP_BACKGROUND_REPORT_PENDING`) 중간 종료다. 전이하지 않고 결과 파일도 쓰지 않으며 `hook-trace.jsonl` 에 그 사유와 task id 만 남긴다(같은 Agent 가 다시 멈출 때 캡처한다) |

- 판정 역할(`feature-validator`·`feature-worker`·`feature-reviewer`)의 `SubagentHandback` 은 PreToolUse 에서 `message` 가 JSON 객체 하나로 파싱되는지 검사하고, 아니면 거부해 같은 턴에 다시 보내게 한다(`hook-trace.jsonl` 의 `HANDBACK_NOT_JSON_OBJECT`, `detail` 은 길이와 끝 40자). 러너의 엄격 파싱과 같은 기준이며 보고를 고치거나 추출하지 않는다. 편집 역할(designer·fixer)의 자유 형식 보고는 검사하지 않는다.
- 다른 호출의 이벤트(`tool_use_id`·세션·agent id 불일치)는 요청 상태를 바꾸지 못하고 `hook-trace.jsonl` 에 흔적만 남는다. 늦은·중복 PostToolUse 는 `RESULT_READY` 를 덮어쓰지 않는다.
- `DISPATCHING` 에서 PostToolUse 가 오지 않으면 **실행 여부 불명**이다. 러너는 재실행 때 메인 전사에서 그 `tool_use_id` 의 도구 결과를 읽어 판정한다.
  - **거부 확인** — 도구 결과가 오류이고 실행 전 거부 종류(다른 PreToolUse 훅·권한 규칙의 거부, 사용자 거절, auto mode 차단)다 → exit 2 `NATIVE_RESULT_REJECTED` / `NATIVE_DISPATCH_DENIED`. 요청 state 는 `DISPATCHING` 그대로이고 Agent 는 실행되지 않았다.
  - **그 밖(불명·실행됨)** → exit 42 로 대기한다. 러너도 훅도 같은 요청을 스스로 다시 보내지 않는다.

### 하지 않는 것

- `dispatch_line` 을 고치거나, 설명을 덧붙이거나, 프롬프트 본문을 직접 옮겨 적지 않는다. 본문은 PreToolUse 훅이 요청의 `prompt_path` 에서 그대로 넣는다(훅이 한 줄이 아닌 dispatch 를 거부한다).
- `Agent` 호출에 `model`·`isolation` 인자를 주지 않는다. 모델은 agent 정의의 full model ID 가 정한다(별칭 인자는 정의보다 우선하므로 훅이 거부한다).
- Agent 의 보고를 요약·재작성해 파일로 쓰거나 러너에 넘기지 않는다. Shell 은 훅이 전사에서 캡처한 원문만 읽는다. Agent 가 "완료"라고 해도 PASS/APPROVE/DONE 은 러너의 게이트가 정한다.
- 실패한 요청을 직접 대신 수행하지 않는다. 다른 Agent 종류·다른 모델·`claude -p` 로 대체하지 않는다.
- `.agent-work/native-agent/` 아래 파일과 `.session-*.native.json` 을 손으로 고치거나 지우지 않는다.
- feature 전용 Agent(`feature-designer|validator|worker|reviewer|fixer`)를 요청 없이 직접 부르지 않는다(훅이 거부한다).

## exit 2 `NEED_USER` `NATIVE_CONTINUATION_UNAVAILABLE` — 자동 재개 감시자를 띄우지 못했다

러너가 감시자 시작 확인을 받지 못했다(잘못된 시간 설정, 기록 쓰기 실패, 감시자 즉시 종료). **dispatch 안내를 출력하지 않았다** — 요청은 `PREPARED` 그대로이고 모델 호출은 없다. detail 의 원인(감시자 로그 `continuation/<id>.supervisor.log`)을 사용자에게 보고하고, 해소한 뒤 같은 명령을 재실행한다. 감시 없이 진행하려면 사용자 결정 뒤 `FEATURE_NATIVE_CONTINUATION=manual` 로 실행한다(그때는 Agent 가 끝난 뒤 메인이 재실행한다).

## agent 정의 사전 준비 — exit 2 `NEED_USER` `NATIVE_AGENT_RESTART_REQUIRED`

Claude Code 는 세션을 시작할 때 `.claude/agents/` 의 정의를 읽는다. 세션 도중에 만들거나 고친 정의는 그 세션이 등록했다는 보장이 없다. 세션 시작 때 `.claude/agents/` 가 없던 프로젝트에서 러너가 정의를 처음 쓴 직후 dispatch 했더니 `Agent type 'feature-…' not found` 로 돌아온 사례가 있다. 그 호출은 PreToolUse 훅이 이미 `DISPATCHING` 으로 기록한 뒤라 실행 여부 불명으로 남고 `discard` 로만 정리된다. 디렉터리가 이미 있던 세션에서 새 정의를 감지하는지는 검증하지 않았다. 그래서 정의는 역할을 처음 부르는 순간이 아니라 미리 만든다.

- **정의의 이름**: 공용 런타임은 `feature-<역할>-<내용 id>.md`(내용 id = 그 버전의 템플릿에 모델·effort 를 채운 내용의 해시 앞 12자리)를 쓰고 파일 이름과 `name` 필드가 같다. 내용이 같으면 버전이 달라도 같은 정의라 새로 등록할 것이 없고, 다르면 다른 파일이라 서로 고쳐 쓰지 않는다. 없을 때만 만든다.
  더는 쓰지 않는 정의는 `feature-skill status` 가 보여 줄 뿐 지우지 않는다(사용자가 정리한다 — 진행 중인 피처가 쓰는 것은 목록에 나오지 않는다). 프로젝트 사본은 `feature-<역할>.md` 하나를 설정에 맞춰 고쳐 쓴다.
- **프로젝트를 준비할 때**: `feature-skill init` 이 프로젝트 설정의 모델·effort 로 native 로 라우팅되는 역할 전부의 정의를 쓴다. `init` 은 `config.sh` 의 문자열로 backend 를 판정하지 않는다. 항상 `prepare-agents` 를 부르고, 그 명령이 로더로 읽은 실제 값(따옴표·`export`·환경 변수 표현식을 평가한 결과)으로 역할마다 판정한다. native 로 라우팅되는 역할이 없으면 아무것도 쓰지 않는다. 이 명령은 대상 프로젝트 루트에서 실행되고, `init` 을 부른 쪽의 `FEATURE_PROJECT_ROOT`·`FEATURE_ORIGIN_ROOT`·`FEATURE_NATIVE_AGENTS_DIR`·`CLAUDE_PID`·`CLAUDE_PROJECT_DIR`·`BASH_ENV` 는 넘겨받지 않는다(다른 프로젝트의 Claude Code 세션에서 실행해도 그 세션의 경로·재시작 판정이 섞이지 않는다). 관리 표식이 없는 같은 이름의 파일은 덮어쓰지 않는다.
- **설정을 바꾼 뒤·세션을 열기 전에**: 원본 저장소에서 `feature-skill exec native-agent-bridge.sh prepare-agents`(기본 버전의 정의). 진행 중인 피처가 다른 버전에 결속돼 있으면 그 피처의 worktree 에서 같은 명령을 한 번 더 실행한다. 프로젝트 사본이면 `bash <skill_dir>/scripts/native-agent-bridge.sh prepare-agents`. 이 명령은 정의 파일만 쓰고 요청·세션 원장·작업 트리는 건드리지 않는다. `TEST_CMD`/`LINT_CMD` 가 `CHANGE_ME` 여도 돈다. 이 명령을 Claude Code 세션 안에서 실행했는데 새로 쓴 정의가 있으면 `[ACTION]` 줄로 그 세션의 재시작을 알린다.
- **러너의 확인**: 러너는 피처 실행의 첫 모델 호출 전(재개 stage 를 정한 뒤, Codex 검증자 같은 유료 호출보다 먼저)과 요청을 발행하기 직전에 같은 함수로 정의를 맞춰 쓰고 등록 증거를 본다. 증거는 대리 증거다. 정의 파일의 수정 시각이 메인 Claude Code 프로세스(`CLAUDE_PID`)의 시작보다 **확실히** 앞서야 한다. Shell 은 Agent 등록 목록을 볼 수 없다.
  일괄 확인(피처 시작·`prepare-agents`)은 프로세스 시작 시각을 한 번 읽어 모든 정의에 쓰고, 요청 직전 확인은 그 정의 파일을 그때 다시 읽는다. 판정 순서는 이렇다. ① 이번 실행이 정의를 만들거나 고쳐 썼으면 시각과 상관없이 막는다(`(이번 실행이 새로 만듦)`·`(이번 실행이 고쳐 씀)`). ② 파일 시각을 읽지 못하면 막는다(`수정 시각을 읽지 못함`). ③ 두 시각을 정수 나노초 구간으로 비교한다. 파일 구간이 시작 구간보다 먼저 끝나야 통과다. 파일이 시작 구간이 끝난 뒤에 시작하면 `시작 후 수정`, 그 밖(같은 시각 포함)은 `정밀도 부족: 선후 불명` 으로 막는다.
  시각의 출처: macOS 에서는 검증된 Rust 런타임(`feature-contract times`)이 커널이 기록한 프로세스 시작(`pbi_start_tvsec`·`pbi_start_tvusec`, 마이크로초)과 파일 수정 시각(`mtime`·`mtime_nsec`, 나노초)을 읽는다. 런타임이 답하지 못하거나 macOS 가 아니면 종전의 `ps` 경과 시간 추정(초 단위, ±1초)과 `stat` 의 초 단위 시각을 쓰고, 이 조합은 종전 규칙(수정 시각 + 2초 ≤ 시작)과 같다. 소수부가 0 인 시각은 초 단위로만 아는 값으로 보고 같은 초 안의 선후를 정하지 않는다.
  막히면 **요청을 만들지 않고** `NATIVE_AGENT_RESTART_REQUIRED` 로 멈추고, detail 은 정의마다 사유와 비교한 두 시각(파일·시작, 추정이면 그렇게 표시)을 보인다.
  처리되지 않은 요청이 `PREPARED` 면 그 요청의 정의만 보고, 요청은 `PREPARED` 그대로 둔다. 같은 호출 지점의 재실행이 `PREPARED` 요청의 dispatch 를 다시 안내하기 직전에도 같은 확인을 한다. 그래서 합의·리뷰 루프를 `feature-run.sh` 없이 단독으로 실행해도 게이트를 받는다(그때는 러너가 `NEED_USER` 로 바꾸지 않으므로 exit 43 과 `[STOP] NATIVE_AGENT_RESTART_REQUIRED` 줄로 끝난다). `DISPATCHING` 이후 상태면 이 확인을 하지 않는다. 그 Agent 가 돌고 있을 수 있어서다. `CLAUDE_PID` 가 없거나 그 프로세스를 볼 수 없으면(터미널 단독 실행) 판정하지 않고 종전대로 진행한다.
- **세션을 연 폴더**: 메인 프로세스의 현재 폴더(`/proc/<pid>/cwd` 또는 `lsof`)가 정의를 읽는 자리인지 함께 본다. 그 폴더나 상위 폴더, 홈의 `.claude/agents/` 에 같은 내용의 정의가 없으면 시각과 상관없이 같은 사유로 멈추고 열어야 할 프로젝트 폴더를 알려 준다. 폴더를 읽지 못하면 이 판정은 하지 않는다.
- **PREPARED 요청의 정의가 없거나 다를 때**: `PREPARED` 요청이 가리키는 정의 파일이 없거나 내용이 요청 발행 때(`agent_definition_sha256`)와 다르면, `CLAUDE_PID` 와 상관없이 같은 사유로 멈춘다. 없는 정의로 dispatch 하면 `DISPATCHING` 에 갇히고, 다른 정의로 dispatch 하면 Agent 가 다 돈 뒤 수용 단계에서 거부되기 때문이다. 러너는 이때 정의를 쓰지 않고, 요청은 `PREPARED` 그대로 둔다. 복구는 사용자 결정 뒤에 한다. `config.sh` 의 모델·effort 를 요청 발행 때 값으로 둔 채 `prepare-agents` 를 실행하면 같은 정의가 나온다. 그다음 세션을 재시작하고 재실행한다. 설정 변경이 의도였다면 `discard` 한다.
- **업데이트·rollback 뒤**: 두 명령은 정의를 만들지 않는다. 새 버전의 역할 템플릿이 달라졌으면 새 피처의 첫 실행이 정의를 쓰고 `NATIVE_AGENT_RESTART_REQUIRED` 로 한 번 멈춘다. 미리 하려면 업데이트 뒤 프로젝트에서 `prepare-agents` 나 `feature-skill init` 을 실행하고 세션을 재시작한다. 템플릿과 설정이 같으면 재시작이 필요 없다.
- **대리 증거의 한계**: macOS 가 아닌 환경(또는 런타임이 시작 시각을 답하지 못할 때)은 초 단위 규칙이라 세션 시작 2초 안에 쓰인 정의는 `정밀도 부족` 으로 막힌다. `CLAUDE_PID` 가 재사용된 pid 면 다른 프로세스의 시작과 비교한다. 프로세스 시작 시각을 바꾸는 설정·환경 변수는 없다. 정의는 러너·`prepare-agents`·`feature-skill init` 만 쓴다는 전제다. 세션 시작 뒤에 정의 파일을 수정 시각을 보존한 채 옮기거나 복원하면(`mv`·`cp -p`·백업 복원) 게이트를 통과한다. 정의 파일은 손으로 옮기거나 복원하지 않는다.

`NATIVE_AGENT_RESTART_REQUIRED` 를 받으면 detail 의 정의 목록을 사용자에게 보여 주고 **Claude Code 세션을 다시 시작(같은 대화 재개 — CLI 는 `claude --continue`/`--resume`)해 달라고 요청**한다. 재시작한 세션에서 같은 `feature-run.sh` 명령을 재실행한다. 정의는 이미 디스크에 있으므로 설정을 바꾸지 않았다면 다시 쓰지 않고 통과한다. 다음은 하지 않는다.
- 재시작 없이 같은 명령을 다시 돌리지 않는다. 같은 사유로 다시 멈출 뿐이다.
- 정의 파일의 수정 시각이나 내용을 손으로 고치지 않는다.
- 다른 Agent 종류·`claude -p`·`CLAUDE_BACKEND` 변경으로 대체하지 않는다.
- 이 중단에서는 모델 호출이 0회이고 dispatch 할 요청도 없다. `PREPARED` 요청이 남은 경우에는 재시작한 세션에서 그 요청의 dispatch 를 한 번 보낸다.

## `NATIVE_DISPATCH_DENIED` — 다른 훅이 dispatch 를 거부했다

1. detail 의 거부 사유(거부한 훅의 문구 그대로)를 **사용자에게 보고하고 멈춘다.** 같은 원인이면 다시 보내도 같은 거부가 난다 — 반복하지 않는다.
2. 거부한 훅을 끄거나 우회하지 않는다. 다른 Agent 종류·다른 모델·`claude -p` 로 대체하지 않는다. `config.sh` 의 모델을 스스로 바꾸지 않는다.
3. 사용자가 정한 뒤, 피처 worktree 루트에서 둘 중 하나를 실행한다(러너가 낸 복구 명령은 `cd <그 요청의 프로젝트 루트> && bash …` 형태다 — 그대로 쓴다).
   - 프로젝트 루트 선택: `FEATURE_PROJECT_ROOT` 가 있으면 그 경로(상대 경로면 실행한 디렉터리 기준의 절대 경로로 확정한다), 없으면 **현재 디렉터리가 속한 git worktree 의 루트**다 — 프로젝트 사본에서는 그 worktree 가 사본이 든 저장소와 같은 저장소(git common dir 일치)일 때만이고, 공용 런타임에서는 기록된 원본과 같은 저장소여야 한다(`PROJECT_PATH_INVALID`). 다른 저장소·git 밖에서는 멈춘다(다른 저장소의 `.agent-work` 로 넘어가지 않는다). 스크립트 경로는 상대·절대 어느 쪽이어도 같다. 다른 worktree 의 요청은 찾지 않는다 — 그 worktree 의 요청 id 가 아니면 '요청 ID 불일치'로 거부한다. agent 정의 위치(원본 저장소의 `.claude/agents/`)는 이 선택과 무관하다.
   - 거부 원인이 해소됐다(사용자가 훅·설정을 고쳤다) → `bash <skill_dir>/scripts/native-agent-bridge.sh redispatch <request_id>`. 거부가 메인 전사에서 확인되고 작업 트리·원본 저장소가 요청 발행 시점 그대로일 때만, 그 시도를 `dispatch_history` 로 옮기고 **같은 요청**을 `PREPARED` 로 되돌린다(같은 id·payload·`session_intent` — 새 Agent 로 바뀌지 않는다). 그 뒤 같은 dispatch 한 줄을 한 번 보낸다.
   - 요청을 버린다(예: 사용자가 그 역할의 모델을 바꾸기로 했다) → `discard <request_id>` 뒤 설정을 바꾸고 재실행한다.
4. 거부가 확인되지 않은 요청에는 `redispatch` 가 거부된다(실행됐을 수 있다). 거부 증거는 그 dispatch 의 `tool_use_id` 에 결속된 것만 쓴다 — 전사 레코드 하나에 도구 결과가 여럿이면 그 레코드의 거부 정보(`toolDenialKind`·`permissionDecision`)가 다른 도구 호출의 것일 수 있으므로 거부로 보지 않는다(`UNKNOWN`). 남은 수단은 사용자 결정 뒤의 `discard` 뿐이다.

## exit 2 `NATIVE_RESULT_REJECTED`

캡처된 결과나 pending 요청이 현재 요청과 결속되지 않았다. 러너는 결과를 수용하지 않았고 자동 재호출·자동 원복·자동 fresh 도 하지 않았다. 그대로 재실행하면 모델 호출 0회로 같은 사유가 나온다. detail 의 코드를 **그대로 사용자에게 보고**하고 멈춘다.

| 코드 | 뜻 |
|---|---|
| `NATIVE_MODEL_MISMATCH` / `NATIVE_EFFORT_MISMATCH` | 전사에서 관측한 모델·effort 가 요청과 다르다(fallback, 전역 override, 정의 미적용). 관측하지 못한 경우도 불수용이다 |
| `NATIVE_PROMPT_HASH_MISMATCH` | Agent 가 실제로 받은 프롬프트가 요청의 payload 와 다르다 |
| `NATIVE_OWNER_SESSION_MISMATCH` / `NATIVE_SESSION_MISMATCH` / `NATIVE_AGENT_TYPE_MISMATCH` | 다른 메인 세션·다른 Agent 의 결과다 |
| `NATIVE_STALE_REQUEST` | 요청 발행 뒤 config 의 모델·effort, agent 정의, 스킬(프롬프트·스키마·브리지), 이 호출의 입력(문서·작업 트리)이 바뀌었다. 워커는 Agent 가 도는 동안 계약 입력(unit 호출은 그 unit closure·projection·확정 문맥, unit 없는 호출은 정본·원장·범위 projection, 워커 규칙·conventions)이 바뀐 경우다 — 워커가 고친 소스는 해당하지 않는다. 수정자는 Agent 가 도는 동안 정본·원장이나 고칠 리뷰 JSON 이 바뀌었거나, 이번 라운드 disposition 파일에 형식 위반(없는 issue id·enum·중복·필드)이 있는 경우다 — 이번 라운드 disposition 파일의 정상 판정 기록과 수정자가 고친 소스는 해당하지 않는다 |
| `NATIVE_READONLY_VIOLATION` | 읽기 전용 역할(검증자·리뷰어) 호출 전후로 작업 트리가 다르다 |
| `NATIVE_WORKTREE_MISMATCH` | 요청의 worktree 와 러너의 작업 트리가 다르다 |
| `NATIVE_WORKTREE_CONFUSION` | 더는 내지 않는다(옛 런타임의 기록에만 있다). 요청 발행 뒤 원본 저장소 변경은 아래 `NATIVE_ORIGIN_CHANGED` 경고로 바뀌었다 |
| `NATIVE_PENDING_BACKEND_CHANGED` | 처리되지 않은 요청이 남았는데 그 역할이 더는 native 로 라우팅되지 않는다(요청 발행 뒤 모델·`CLAUDE_BACKEND` 변경). 같은 호출 지점이어도 CLI 를 부르지 않는다. 요청 state 는 그대로다 — 설정을 되돌려 재실행하면 같은 요청이 이어지고, 변경이 의도라면 사용자 결정 뒤 discard 한다 |
| `NATIVE_DISPATCH_DENIED` | dispatch 가 실행 전에 거부됐다(다른 PreToolUse 훅·권한 규칙·사용자 거절). Agent 는 실행되지 않았고 요청 state 는 `DISPATCHING` 그대로다 — 위 "`NATIVE_DISPATCH_DENIED`" 절차를 따른다 |
| `NATIVE_PENDING_MISMATCH` | 처리되지 않은 요청이 남았는데 러너가 다른 호출 지점에 도달했다(그 사이 문서·설정·체크포인트가 바뀜) |

`NATIVE_STALE_REQUEST` 의 "스킬이 바뀌었다"는 프로젝트 사본의 파일이 바뀐 경우다. 공용 런타임의 버전은 바뀌지 않으므로 `feature-skill update` 나 `rollback` 이 대기 중인 요청을 낡게 만들지 않는다.

복구는 사용자가 정한다(`NATIVE_DISPATCH_DENIED` 의 재시도는 `redispatch` — 위 절). 요청을 버리고 같은 호출 지점에서 새 요청을 받으려면, 사용자 승인 뒤 **피처 worktree 루트에서** `bash <skill_dir>/scripts/native-agent-bridge.sh discard <request_id>` 를 실행한다 — 작업 트리가 요청의 호출 전 tree 와 같을 때만 치운다. Agent 가 남긴 변경이 있으면 거부하므로, 변경을 유지할지 되돌릴지 사용자가 먼저 정한다(자동 원복 없음).

`discard` 는 요청 파일에 버리기 전 state(`abandoned_from_state`)를, `DISPATCHING`·`DISPATCHED` 였으면 실행 여부 판정(`abandoned_dispatch_evidence` — `verdict` 는 `DENIED`·`EXECUTED`·`UNKNOWN`)도 남긴다. 나중의 사슬 복구는 이 기록으로 버린 시도가 끝났는지 판정한다. 보낸 적 없는 요청(`PREPARED`), 거부가 확인된 요청, 결과 캡처 파일이 있는 요청만 끝난 것으로 본다. 그 밖의 요청은 아직 돌 수 있으므로 복구 계획이 막힌다(`references/exit-states-resume.md` 의 `UNIT_CHECKPOINT_CHAIN_STALE`). 버린 요청은 완료나 PASS 의 근거가 아니다. `requests/`·`abandoned/`·`worker-delivered.json` 을 고치거나 치우지 않는다.

## 경고 `NATIVE_ORIGIN_CHANGED` (중단 아님)

- native Agent 는 메인 세션의 cwd(보통 원본 저장소)에서 돈다. 브리지는 요청 발행 때 원본의 HEAD·작업 상태 tree 를 기록하고, 수용·`redispatch` 때 달라졌으면 `[WARN] NATIVE_ORIGIN_CHANGED(<stage>)` 로 HEAD 변화와 바뀐 경로를 보이고 `.agent-work/native-agent/origin-changes.jsonl` 에 남긴다. 결과 수용은 막지 않는다(2026-11-30 사용자 결정 — CLI 호출 시절처럼 다른 피처의 finalize·사용자 편집·커밋으로 정상 결과를 버리지 않는다). 비교하지 못했으면 같은 코드에 `comparable:false`·사유가 붙는다.
- 다른 피처의 finalize·사용자 편집인지, Agent 가 worktree 대신 원본을 고친 것인지는 구별하지 않는다. 이 경고(러너 출력·`live.log`)를 보았거나 `origin-changes.jsonl` 에 새 행이 있으면 다음 보고에서 request id·바뀐 경로를 **그대로 사용자에게 전달**한다. DONE 사후 보고서의 `failure_analysis` 에도 `NATIVE_ORIGIN_CHANGED` 로 집계된다. 원본을 되돌리지 않는다.

## 그 밖의 중단

- `SESSION_CLI_MISMATCH` / `WORKER_SESSION_MISMATCH`: 그 key 의 세션이 다른 backend(`claude -p`·codex·native)에 결속돼 있다. 진행 중인 피처는 시작한 backend 로 마친다 — 묵시적 마이그레이션은 없다. 워커는 피처 전체에서 Agent 하나를 `SendMessage` 로 재개하며(unit·test-fix·check-fix·review-gap·verify worker-fix 모두), 세대 교체는 검증된 `worker-handoff.json` 뒤에만 새 Agent 를 연다. 그 Agent 가 다른 메인 세션에 결속돼 있으면 `WORKER_SESSION_MISMATCH` 로 멈춘다.
- `NATIVE_PARENT_SESSION_LOST`: 재개할 Agent 가 다른 메인 세션에 결속돼 있다(`/clear`·새 세션). 원래 세션을 재개(`claude --resume`)해 재실행하거나 사용자가 재시작 방식을 정한다. 새 Agent 를 조용히 만들지 않는다.
- `NATIVE_PENDING_CONTRACT_STALE`: 처리되지 않은 native 워커 요청이 있는데 계약·원장·요청 출처가 바뀌어 design·impl 합의가 무효다. 요청은 그대로 두고 멈췄다(재합의 우회 없음). 대응은 `references/exit-states-resume.md` 의 같은 절이다.
- `NATIVE_MODEL_OVERRIDE` / `NATIVE_EFFORT_OVERRIDE`: `CLAUDE_CODE_SUBAGENT_MODEL_FORCE`·`CLAUDE_CODE_EFFORT_LEVEL` 이 정의의 모델·effort 를 덮는다. 해제하고 메인 세션을 다시 시작한다.
- `NATIVE_AGENT_DEFINITION_CONFLICT`: `.claude/agents/` 의 그 정의 파일이 사용자 파일이거나(관리 표식 없음), 공용 런타임에서 내용이 이름의 내용 id 가 가리키는 것과 다르다. 러너는 덮어쓰지 않는다. 사용자가 그 파일을 다른 이름으로 옮기거나 지운 뒤 재실행한다.
- Agent 종류를 찾지 못함(`Agent type 'feature-…' not found`): 세션이 시작할 때 없던 정의다. 예방은 위 "agent 정의 사전 준비"가 맡는다. `CLAUDE_PID` 를 볼 수 있는 러너는 등록 증거가 없는 정의로 요청을 만들지 않는다. 그래서 이 오류는 주로 터미널 단독 실행이 발행한 요청이나 이 기능 이전에 발행된 요청에서 난다. 이 오류가 돌아오면 다시 보내지 말고 같은 러너 명령을 재실행해 요청 state 를 확인한다. 안내는 state 에 따라 다르다. 우리 PreToolUse 훅이 정상 등록돼 있으면 시도가 먼저 기록되므로 보통 `DISPATCHING` 쪽이다.
  - `PREPARED` 그대로(PreToolUse 훅이 그 호출을 기록하지 않았다): Claude Code 세션을 재시작(같은 대화 재개)한 뒤 그 dispatch 를 한 번 보낸다(기존 1회 dispatch 계약 그대로).
  - `DISPATCHING`(훅이 시도를 기록했다): 실행 전 거부가 증명되지 않는다. 러너는 이 오류를 알려진 거부 종류(`toolDenialKind`)가 함께 있어도 `UNKNOWN` 으로 판정하고 exit 42 로 대기한다(`NATIVE_DISPATCH_DENIED` 가 아니다). 세션을 재시작한 뒤에도 그 요청을 다시 dispatch 하지 않고, `redispatch` 는 거부 증거가 없어 거절된다. 모델이 실행됐는지(진행 중인 Agent·작업 트리 변경)를 사용자와 확인하고, 사용자 결정 뒤 `discard` 로만 정리한다(작업 트리가 호출 전 tree 와 같아야 하며 "거부가 확인되지 않았다" 경고가 붙는다). 자동 재호출·자동 fresh·CLI 대체는 없다. `discard` 뒤에는 Claude Code 세션을 다시 시작한 다음 재실행한다. 정의는 이미 디스크에 있으므로 새 세션이 시작할 때 읽는다.
- `hook-trace.jsonl` 의 `STOP_BACKGROUND_PENDING`·`STOP_BACKGROUND_REPORT_PENDING`(과 `detail` 의 task id)은 진단 정보다. 백그라운드 명령은 오래 걸릴 수 있으므로 기다리는 것이 정상이다. 오래도록 종결 알림이나 새 보고가 오지 않으면 요청 state·사유·task id 를 사용자에게 보고하고 멈춘다 — 자동으로 다시 dispatch 하거나 요청을 버리지 않는다. 사용자가 버리기로 정했더라도 먼저 그 Agent 와 백그라운드 명령이 실제로 멈췄는지 확인한다(실행 중인 작업 위에서 원복·`discard` 하지 않는다). `discard` 의 작업 트리·요청 결속 검사는 그대로다.
- `DISPATCHING`·`DISPATCHED` 에서 Agent 가 끝났는데도 결과가 캡처되지 않으면 훅 등록(`.claude/settings.json` 의 PreToolUse·PostToolUse·SubagentStop)과 `.agent-work/native-agent/hook-trace.jsonl` 을 확인하고 사용자에게 보고한다. Agent 가 실행됐을 수 있으므로 다시 dispatch 하지 않는다.

## 전제와 한계

- 러너는 이 대화형 세션의 Bash 에서 실행한다. 터미널에서 단독 실행하면 요청만 발행하고 exit 42 로 끝난다 — 그 요청은 대화형 세션이 dispatch 해야 한다.
- 자동 재개의 한계: 깨우기는 Claude Code 의 `asyncRewake`(exit 2 가 유휴 세션을 깨운다 — 2.1.337 문서 기준)와 백그라운드 Bash 완료 알림에 기댄다. 연속 깨우기 상한(8회)·훅 timeout 강제는 Claude Code 의 동작이고, timeout 에 걸린 훅은 출력 없이 끝난다. 스모크는 훅의 exit 코드·출력까지만 본다 — 실제 CLI 확인 범위는 `docs/testing.md` "깨우기 실환경 확인" 에 있다. 훅은 세션 시작 때 등록되므로 `feature-skill init` 뒤나 훅 설정을 바꾼 뒤에는 Claude Code 세션을 다시 시작한다 — 그 전에는 다음 입력 알림만 남을 수 있다. native 요청을 기다리는 동안 훅 `timeout` 을 바꾸는 것은 지원하지 않는다(훅은 시작할 때의 등록으로 끝나지만 대기 예산 판정은 설정 파일을 다시 읽는다). 호스트·Claude 프로세스가 모두 끝난 상태에서 즉시 재개를 보장하지 않는다(`OWNER_SESSION_GONE` 으로 멈추고 요청을 보존한다).
- Agent 의 작업 디렉터리는 이 세션의 cwd 다(피처 worktree 가 아닐 수 있다). payload 가 `worktree_root` 절대 경로와 "상대 경로는 worktree_root 기준" 을 전달하고, 범위 위반은 기존 Shell 게이트와 원본 저장소 상태 대조가 사후에 잡는다. 이 세션이 그 worktree 를 읽고 쓸 수 없으면(`--add-dir`/`/add-dir` 미설정) Agent 가 유효한 결과를 내지 못한다.
- 비용: native subagent 는 비용을 보고하지 않는다. usage 행은 전사에서 관측한 토큰(`usage_observation_status: transcript` — 미관측이 아니다)을 담고, 금액은 그 토큰을 Claude API 표준 요금(`scripts/lib/telemetry.sh` 의 `claude_model_pricing`, `pricing_basis` 에 조회 날짜)으로 환산한 **추정치**(`cost_kind: estimated`)다 — 입력·캐시 읽기·캐시 쓰기(5분/1시간 TTL 별 단가)·출력. 구독 사용량이나 실제 청구액이 아니다(구독 한도는 그대로 소모된다).
- 거부된 실행의 사용량: 출처 결속 검사(캡처·request id·프롬프트 해시·worktree·role/session·agent 종류·소유 세션·agent id)를 통과한 뒤 결과 수용 검사(관측 모델·effort, `NATIVE_STALE_REQUEST`, `NATIVE_READONLY_VIOLATION`)에서 거부되면, 요청을 `REJECTED` 로 표시하기 전에 그 실행의 usage 행을 `success: false`·`exit_code: 43`·`usage_error` 에 거부 코드로 남긴다. 관측 모델이 하나가 아니면 비용은 `unknown` 이다. 출처 결속에서 거부된 요청과 이미 `REJECTED` 인 요청의 재실행은 행을 쓰지 않는다. 같은 `invocation_id`·같은 `success` 의 행이 이미 같거나 더 완전한 관측으로 있으면 다시 쓰지 않는다.
- 비용을 환산할 수 없으면 0 이 아니라 `unknown` 이다: 가격표에 없는 모델, 구간 요금 모델(`claude-haiku-5-5`)인데 구간을 확정할 수 없는 요청(본 모델 호출이 여럿 합쳐진 요청, 그 모델로 돈 Advisor, 요청별 내역이 없는 캡처), 캐시 쓰기의 TTL 구분이 전사에 없는 경우, fast mode·US 전용 추론 요청이 섞인 경우, 전사의 usage 가 불완전하거나 없는 경우.
- 비용 관측은 본 요청과 Advisor를 나눠 검증한다. 검증 가능한 금액은 합산하되 남은 미관측·불완전·미등록·TTL 충돌을 별도 표시한다. 상세 요청 배열이 없는 이전 캡처는 USAGE_ITERATIONS_EXCLUDED 등 종전 규칙을 적용한다. 비용 관측 실패는 결과 수용이나 모델 재호출의 근거가 아니다.
- 늦은 요청의 재관측: 캡처 뒤에 같은 인계의 요청이 전사에 더 적히면 다음 쓰기 가능한 비용 집계(일반 중단·완료·완료 재조회·피처 예산 검사)가 그 요청의 인계 범위만 다시 읽어 `usage.jsonl` 에 같은 `invocation_id` 의 보정 행(`observation_revision`)을 덧붙인다. 최초 캡처가 완전 관측이었어도 같다.
  확인한 요청이 모두 들어 있고 세션·agent id 가 맞을 때만 보정한다. 같은 Agent 의 다음 인계는 앞 호출에 합치지 않는다. 전사가 없거나 줄었거나 바뀌었으면 확인액을 유지하고 사유를 `native-agent/usage-reobservations.jsonl` 에 남긴다. 캡처·보고·요청·승인 기록은 바꾸지 않고, 워커 재호출이나 결과 재수용의 근거로 쓰지 않는다.
- 컨텍스트 측정(`context_last_turn`)은 비용 관측과 따로 간다. 워커 세션 교체 판단의 실측값이라, 비용이 `unknown`·관측이 `partial` 이어도 마지막 본 모델 호출의 입력이 검증되면 그대로 남긴다. 훅은 인계 이후 마지막 assistant 레코드의 usage 만 본다(앞선 요청으로 거슬러 올라가지 않는다): `usage.iterations` 에 항목이 있으면 그중 마지막 `type: message` 항목(`context_source: last_message_iteration` — 보조 모델 호출이 낀 요청의 usage 합계는 본 모델 호출 여러 번의 합이라 컨텍스트 크기가 아니다), 없으면 그 요청의 usage(`last_request_usage`)에서 입력·캐시 읽기·캐시 쓰기를 더한다. 세 필드 중 하나라도 없거나 숫자가 아니거나 음수면, 또는 `iterations` 에 쓸 수 있는 `message` 항목이 없으면 `null` 이다 — 합계나 앞선 요청으로 대신하지 않는다. 세션 교체는 unit·세대·Agent 의 모든 호출 행에 관측값이 없을 때 판단을 보류하고 세션을 유지한다(측정값이 없다고 새 세션을 만들지 않는다 — `references/pipeline-contracts.md`).
- `context_peak` 은 같은 호출(인계 이후)에서 본 모델 호출 컨텍스트의 최대값이다 — `context_last_turn`(마지막 호출)과 따로 잰다. assistant 레코드를 `message.id` 로 묶어 요청마다 마지막 레코드만 쓰고(id 가 없는 레코드는 하나씩), `usage.iterations` 가 비어 있지 않은 배열이면 그 안의 `type: message` 항목 하나하나(보조 모델 항목 제외), 없거나 빈 배열이면 요청의 usage 자체를 본 모델 호출 하나로 본다(배열이 아니면 기여하지 않는다). 호출마다 입력·캐시 읽기·캐시 쓰기를 더하고, 세 필드가 모두 0 이상의 숫자인 호출만 쓴다(누락을 0 으로 읽지 않는다). 호출·요청의 합은 쓰지 않으며, 쓸 수 있는 호출이 없으면 `null` 이다.
- 압축 관측: 훅이 인계 이후 `compact_boundary` 레코드 수와 그 `compactMetadata.preTokens`(0 이상 숫자) 의 최대값을 캡처하고, usage 행은 `context_compacted`(압축이 있었는가)·`context_compactions`(횟수)·`compaction_pre_tokens`(최대값, 없으면 `null`)로 남긴다. 관측 기록일 뿐 교체 판단에 쓰지 않는다. `context_peak` 과 압축 필드도 비용 관측 판정(`usage_observation_status`)과 무관하게 캡처 값을 옮긴다(그 필드가 없는 옛 캡처의 행은 `null`).
- 창 크기: native 런타임은 컨텍스트 창 크기를 노출하지 않는다(조사 결과). usage 행의 `context_window` 와 `context_window_source` 는 `null` 이다 — 임의 값으로 채우지 않는다.
- 워커 행 표식: WORKER 행에만 `unit_id`(그 호출이 속한 unit, unit 밖 워커 호출 — verify worker-fix·review-gap·check-fix — 은 `null`)와 `worker_generation`(호출 시점 `worker-session.json` 의 `generation`)이 있다. `run_worker` 가 호출 직전에 정해 브리지에 넘기고 직후에 지운다(요청 재실행 pass 도 같다). 저널을 읽지 못하면 표식 없는 행이 된다. 다른 역할의 행에는 두 키가 없다.
