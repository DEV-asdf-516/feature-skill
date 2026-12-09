# feature-skill

Claude Code용 다중 에이전트 합의 파이프라인 스킬.

복잡한 피처 하나를 두고 역할이 분리된 AI 실행들이 설계를 합의하고 구현 문서를 합의하고 구현한 뒤
리뷰가 수렴하면 최종 테스트까지 끝낸다. 문서는 검증자와 합의될 때까지 구현을 시작하지 않는다. 리뷰어가 승인하지 않으면 파이프라인도
끝나지 않고 막히면 사람에게 올라온다.

## 역할

역할은 고정이지만 **어느 계열로 돌릴지는 모델 ID 로 정한다**: `claude*` → claude, `gpt-*`/`o*`/`codex*` → codex(실행 수단은 아래 두 backend 설정이 정한다). 이름으로 정할 수 없는 모델은 `config.sh` 의 `<ROLE>_CLI=claude|codex` 로 명시한다. 아래 CLI 열은 기본 설정 기준이다. 각 역할이 요구하는 실행 형태(읽기 전용+스키마 JSON / 편집)는 두 CLI 의 플래그로 각각 옮겨진다(`config.sh` 의 `run_readonly_json_role` / `run_edit_role`).

**Claude 모델의 실행 backend (`config.sh` `CLAUDE_BACKEND`).** `claude*` 모델을 무엇으로 실행할지는 역할이 아니라 이 설정 하나가 정한다. `gpt-*`/`o*`/`codex*` 는 이 값과 무관하게 codex 계열이며 아래 `CODEX_BACKEND` 를 따른다.

| 값 | 실행 | 비고 |
|---|---|---|
| `native` (기본값) | 현재 대화형 메인 Claude Code 세션의 네이티브 Agent(`.claude/agents/feature-<역할>.md`) | `claude -p` 0회. Shell 이 요청을 발행하고 exit 42(`NATIVE_AGENT_REQUIRED`)로 돌아오면 메인이 dispatch 한 줄로 `Agent`/`SendMessage` 를 호출한다. 결과가 준비되면 러너가 exit 42 전에 띄운 감시자(`scripts/native-continuation.sh`)가 같은 피처를 자동으로 재개하고, 결과는 `asyncRewake` 훅(`feature_native_wake.sh`)·다음 입력 알림(`feature_continuation_notice.sh`)이 메인에 전달한다. 훅(`feature_native_agent.sh`)이 전사에서 캡처한 원문만 Shell 이 검증·수용한다. 모델 이름과 어긋나는 `<ROLE>_CLI` 재정의는 오류다 |
| `legacy_cli` | 종전의 `claude -p` | 이미 `claude -p` 로 진행 중인 피처를 마칠 때와 CLI 어댑터 회귀용 |

- 현재 상태(2026-11-23): 다섯 역할 모두 native 인계가 연결돼 있고 mock 스모크 세 개를 통과한다 — `tests/smoke-native-bridge.sh`(브리지·훅 계약), `tests/smoke-native-worker.sh`(워커: unit 직렬·test-fix·verify worker-fix·세대 교체·결과 불확실), `tests/smoke-native-pipeline.sh`(설정은 다섯 역할 전부 native 지만 이 종단 시나리오가 실제로 호출하는 역할은 검증자·워커·리뷰어·수정자 넷이다 — 검증자가 PASS 하므로 디자이너 호출이 없다: 합의 → 워커 → check-fix → 리뷰어 → 수정자 → 종결 리뷰 → DONE, 리뷰 출력 계약 위반, 리뷰어 DOC_GAP → review-gap 워커, 수정자 실행 중 계약 정본·원장·리뷰 JSON 변경과 disposition 파일 위반의 불수용. native 디자이너는 `smoke-native-bridge.sh` 의 합의 루프 사례(BLOCK → 디자이너 → PASS)가 검증한다 — 다섯 역할을 한 번에 도는 단일 종단 사례는 없다). 기본값은 `native` 다(2026-11-23 전환). `claude -p` 어댑터를 검증하는 기존 스모크는 `CLAUDE_BACKEND="legacy_cli"` 를 명시해 고정한다. 이미 설치된 프로젝트의 `config.sh` 는 install 이 덮어쓰지 않으므로 그쪽 값이 그대로 유지된다. `CLAUDE_BACKEND` 줄이 없거나 빈 값이면 `native` 다(2026-12-01 변경 — 그전에는 `legacy_cli`). `legacy_cli` 는 명시했을 때만이다.
- **실모델 검증 범위**(Claude Code 2.1.330, 2026-11-23): 디자이너·워커·리뷰어·수정자의 신규 `Agent` 호출과 `SendMessage` 재개가 Shell 수용까지 확인됐다 — PreToolUse `updatedInput` 적용(프롬프트 해시 일치), agent 정의의 full model ID·effort 적용, 같은 agent id·대화 문맥 유지, 세션 cwd 밖 worktree 읽기·쓰기, SubagentStop 캡처. 검증자·리뷰어를 codex 로 둔 혼합 구성의 작은 피처 종단(DONE)도 확인됐다. 실모델 미검증: 검증자 native, 워커의 test-fix·check-fix·review-gap·verify worker-fix 호출 지점, 세대 교체, `--feature` worktree 모드, 다섯 역할 전부 Claude 인 종단, 그리고 PostToolUse 실행 확인(`DISPATCHING → DISPATCHED`)의 실제 페이로드(mock 과 기존 전사 대조만 했다). 관측된 주의점: `.claude/agents/` 디렉터리가 세션 시작 때 없었으면 세션 재시작이 필요하고, SubagentStop 이 보고 레코드가 전사에 쓰이기 전에 발화할 수 있어 훅이 잠깐 기다리며 다시 읽는다(끝까지 없으면 `NO_REPORT` — 성공으로 받지 않는다).
- dispatch 상태는 `PREPARED → DISPATCHING → DISPATCHED → RESULT_READY → CONSUMED` 다. PreToolUse 는 시도만 기록하고(`DISPATCHING`), 같은 `tool_use_id` 의 PostToolUse 가 실행 성공을 확인해야 `DISPATCHED` 가 된다. 다른 PreToolUse 훅이 호출을 거부하면 러너가 메인 전사에서 거부를 확인해 `NATIVE_DISPATCH_DENIED`(NEED_USER)로 올린다 — 재시도는 사용자 결정 뒤 `native-agent-bridge.sh redispatch <request_id>`(같은 요청), 정리는 `discard`. 실행 여부가 불명인 요청은 자동으로 다시 보내지 않는다.
- agent 정의(`.claude/agents/feature-<역할>.md`)는 역할을 처음 부를 때가 아니라 미리 만든다. `install.sh` 가 설치 때 native 로 라우팅되는 역할 전부의 정의를 쓴다. `config.sh` 의 모델·effort 를 바꿨으면 Claude Code 세션을 열기 전에 `bash .claude/skills/feature/scripts/native-agent-bridge.sh prepare-agents` 를 실행한다. 러너는 피처 시작(유료 호출 전)과 요청 발행 직전에 정의를 다시 대조한다. 정의가 메인 Claude Code 프로세스(`CLAUDE_PID`)보다 나중에 쓰였으면 요청을 만들지 않고 `NEED_USER` `NATIVE_AGENT_RESTART_REQUIRED` 로 멈춘다. 그때는 세션을 다시 시작(같은 대화 재개)한 뒤 같은 명령을 재실행한다. 세션 도중 만든 정의로 dispatch 하면 `Agent type … not found` 로 돌아오고, 그 요청은 `DISPATCHING`(실행 여부 불명, `discard` 로만 정리)에 갇힌다. 이 판정은 수정 시각을 대조하는 대리 증거이고, Claude Code 의 등록 동작 자체는 검증하지 않았다.
- 진행 중인 피처의 세션은 backend 를 바꿔도 자동으로 옮겨 가지 않는다(`SESSION_CLI_MISMATCH`). 절차와 중단 코드는 `.claude/skills/feature/references/native-agent.md`.
- 결과 전달(`FEATURE_DELIVERY_MODE`, 환경 변수): `envelope`(기본)이면 깨우기·다음 입력 알림 훅이 `scripts/native-envelope.sh` 로 같은 감시 기록에서 같은 `[FEATURE-ENVELOPE v1]` envelope 을 만든다. `NEXT_NATIVE` 는 다음 요청이 `PREPARED` 이고 이 세션이 보낼 수 있을 때만 러너 exit 42 출력과 바이트 동일한 dispatch 안내 하나를 싣고 러너 로그 꼬리는 싣지 않는다. `NEED_USER`·`NEED_DOCS`·`RUNNER_EXIT_0` 은 run-state 의 상태·사유·detail 과 `[SKILL REFERENCE]` 줄을 원문으로, 오류·중단은 러너 출력 끝 `FEATURE_ENVELOPE_DIAG_LINES`(기본 40)줄을 붙인다. 이미 처리된 결과(다음 요청 dispatch 됨, 나중 러너 실행)는 다시 알리지 않는다. `legacy` 는 종전 문구(끝 40줄)다. 러너는 실행을 끝내는 모든 종료에서 마지막에 `[FEATURE-RESULT v1]` 블록(종료 코드·상태·사유·detail·참조 줄, exit 42 이고 `PREPARED` 면 dispatch 안내)을 출력하고 같은 필드를 `.agent-work/last-result.json` 에 쓴다(읽기 전용 모드·인자 오류 제외). Claude Code 자체의 작업 완료 알림은 프로젝트 훅으로 끌 수 없다.

**Codex 모델의 실행 backend (`config.sh` `CODEX_BACKEND`).** `gpt-*`/`o*`/`codex*` 모델을 무엇으로 실행할지도 역할이 아니라 이 설정 하나가 정한다.

| 값 | 실행 | 비고 |
|---|---|---|
| `app_server` (기본값) | 하네스가 로컬 `codex app-server`(stdio JSON-RPC)를 자식 프로세스로 직접 띄워 thread/turn 을 관리한다(`scripts/codex-app-server.sh` + 설치된 Rust 실행 파일 `bin/feature-codex-app-server`) | `codex exec` 0회. 로컬 codex 바이너리와 기존 codex 인증·설정을 그대로 쓴다(Node.js·daemon·네트워크 listener 없음). 실패해도 `codex exec` 로 자동 대체하지 않는다 |
| `legacy_exec` | 종전의 `codex exec` / `codex exec resume` | 이미 `codex exec` 로 진행 중인 피처를 마칠 때와 CLI 어댑터 회귀용. 명시했을 때만 쓰인다 — `CODEX_BACKEND` 줄이 없거나 빈 값이면 `app_server` 다(2026-12-01 변경) |

- native Agent 와 달리 exit 42 가 없다 — Shell 이 자식 프로세스를 직접 띄우므로 Codex 역할 호출은 한 번의 러너 실행 안에서 끝난다. 호출 1회 = 프로세스 1개 = turn 1개이고, 이어지는 것은 codex 가 저장하는 thread 다(수용된 key 는 세션 원장의 thread id 로만 `thread/resume`).
- `turn/start` 를 보내기 전에 전송 의도를 `.agent-work/.session-<key>.codex-turn.json` 에 남기고 `PREPARED → THREAD_READY → SEND_UNCONFIRMED → RUNNING → RESULT_READY → CONSUMED → ACCEPTED` 로 전이한다. 전송 뒤 서버 종료·timeout·스트림 손상은 `UNKNOWN` 이고, 재실행은 모델 호출 0회로 멈춘다(`CODEX_TURN_UNCERTAIN`). 확인은 조회 전용 `codex-app-server.sh status|reconcile`, 정리는 사용자가 정한 뒤의 `discard` 다.
- 결과는 그 호출의 thread/turn 에 결속된 완료 agentMessage 뿐이다(델타·다른 turn·과거 파일 아님). 서버의 승인 요청은 수락하지 않고, 모델·sandbox·승인 정책이 요청과 다르게 돌아오면 turn 을 보내기 전에 멈춘다. 읽기 전용 역할은 호출 전후의 작업 트리·git index 가 다르면 판정을 쓰지 않고(`CODEX_APP_SERVER_READONLY_VIOLATION`), 그 스냅샷을 만들지 못하면 실행하지 않거나 결과를 쓰지 않는다(`CODEX_APP_SERVER_READONLY_SNAPSHOT_FAILED`).
- 편집 역할(워커·디자이너·수정자)의 호출이 완료 여부 불명(`UNKNOWN` 등)으로 끝나면 범위 안 변경이 있어도 다음 리뷰어·검증자로 넘기지 않고 세션도 확정하지 않는다(`CODEX_TURN_UNCERTAIN`, 재실행도 모델 0회). turn 이 끝난 것이 확인된 실패(`TURN_FAILED`)만 종전의 `CLI_EXIT_STATUS_MISMATCH` 경로로 독립 검증을 받는다.
- 워커의 하위 Agent 금지는 워커 프로세스에만 `agents.enabled=false`·`features.multi_agent_v2=false`·`features.multi_agent=false` 를 붙이고, 그 프로세스의 유효 설정·기능 상태를 읽어 확인한 뒤에만 turn 을 보낸다. 확인하지 못하면 모델 호출 전에 멈춘다(`CODEX_APP_SERVER_AGENTS_POLICY_*`). 사용자 전역 codex 설정은 바꾸지 않는다.
- 현재 상태(2026-11-24): 다섯 역할 모두 같은 두 헬퍼(`run_readonly_json_role` / `run_edit_role`)에서 App Server 로 위임되고 mock 스모크 두 개를 통과한다 — `tests/smoke-codex-app-server.sh`(가짜 App Server 프로세스로 핸드셰이크·신규/재개·스키마·역할 정책·크래시 재개·완료 분기·backend 변경·격리·사용량; 리뷰어·검증자·워커·수정자·디자이너를 어댑터 단위로 호출), `tests/smoke-codex-app-server-pipeline.sh`(실제 `feature-run.sh` 로 Codex 검증자·워커(신규 + 같은 thread 재개)·리뷰어(재개) + native 수정자 혼합 종단, 검증자 호출 중 서버 종료의 복구 포함). Codex 디자이너의 합의 루프 한 바퀴는 종단으로 돌리지 않았다(불명으로 끝난 Codex 디자이너·수정자가 다음 검증자·리뷰어로 넘어가지 않는 것은 루프 단위로 확인). 설치된 codex(0.169.1)로는 모델 호출 없이 프로토콜 스키마·`initialize` 프레이밍·`agents.enabled` 키 인식만 확인했다. **실제 Codex 모델 호출은 3회뿐이다**(codex-cli 0.169.1, 2026-11-24 — 리뷰어 신규 1 turn + 다른 프로세스에서 같은 thread 재개 1 turn, 워커 신규 1 turn). 읽기 전용 2회로: `thread/start`·`thread/resume`·`turn/start` 의 실제 응답과 최종 메시지 추출, 세션 수용, `thread/tokenUsage/updated.total` 이 프로세스를 넘어 누적된다는 것(재개 호출의 사용량이 `complete` 로 기록됨)까지 확인됐다. 워커 1회로: `workspace-write`·승인 없음으로 셸 명령 실행(`commandExecution`), 하위 Agent 금지의 유효 적용 확인(thread 기준 조회 포함), 프롬프트에 모양을 적지 않은 결과가 `outputSchema` 모양대로 온 것, `last` 가 모델 요청 단위라는 것(`context_last_turn` 의 근거)이 확인됐다. **편집 역할의 필수 훅 게이트**: codex 는 신뢰하지 않은 프로젝트의 훅을 로드하지 않고, 프로젝트를 신뢰했어도 검토되지 않은 훅 정의는 돌리지 않는다. 그래서 워커·수정자·디자이너 호출은 그 프로세스의 `hooks/list` 로 `PreToolUse` 의 `worker_guard.sh` 가 등록·활성·신뢰 상태인 것을 확인한 뒤에만 `turn/start` 를 보내고, 확인하지 못하면 모델 0회로 멈춘다(`CODEX_APP_SERVER_HOOK_GATE_*`). 신뢰 설정은 사용자가 관리한다 — 하네스는 판정만 하고 `~/.codex/config.toml` 을 고치지 않는다. linked worktree 는 원본 저장소의 프로젝트 신뢰를 물려받고 훅의 신뢰 key 도 원본 경로로 나온다(모델 호출 없이 조회로 관측했고, 원본에서 신뢰한 훅이 worktree 에서 통과하는 것은 아래 실모델 프로브로 확인했다). 위 워커 1회는 이 게이트가 없던 때의 호출이라 훅 기반 보호의 증거가 아니다. 가드 스크립트 자체의 우회는 계약 세대를 올려 가며 막았다 — 2 세대: `git -C . commit` · 허용 삭제에 섞은 다른 삭제 · `apply_patch` 의 Delete File · 입력 해석 실패 시 허용, 3 세대(2026-11-25): 허용 접두사 뒤의 변수·글로브·중괄호 확장 대상(`.agent-work/$X`) · 프로젝트 밖으로의 이동(`mv`, `apply_patch` 의 Move to — 프로젝트 안의 이름 바꾸기는 허용, `git mv` 는 index 조작으로 차단) · 심볼릭 링크를 거친 삭제 · `.codex/`(가드·훅 정의)를 대상으로 한 `apply_patch`. 무과금 회귀 `tests/smoke-worker-guard.sh` 가 본다. 게이트는 옛 세대 가드를 거르고, 세대 줄만 붙인 가드는 파일 지문(sha256)을 검토된 지문 — 배포본의 지문 또는 사용자가 `CODEX_APP_GUARD_REVIEWED_SHA256` 에 등록한 지문 — 과 대조해 거른다(`script_unreviewed`). 게이트는 가드 스크립트를 실행하지 않는다(신뢰 확인 전·sandbox 밖 실행은 2026-11-25 외부 리뷰 P1 로 제거). 훅 정의는 명령이 글자 그대로 같고 matcher 가 없어야 통과다(`command_mismatch` · `matcher_scoped`). 가드 파일 자체는 codex `workspace-write` sandbox 가 `.codex/` 쓰기를 거부하는 것(모델 호출 없이 셸 경로만 확인)과 turn 전후 지문 대조(`CODEX_APP_SERVER_HOOK_FILES_CHANGED` — 사후 탐지)가 맡는다. 실모델 프로브(`guard` 모드) 2회(2026-11-25)로 신뢰된 훅이 실제 turn 에서 셸의 삭제·`git add` 와 `apply_patch` 의 Delete File·프로젝트 밖 Move to·`.codex/` 수정을 거부하는 것(2차 실행: `hook/completed` 의 `blocked` 5건 — 금지 호출 다섯 개 전부, 파일·index·가드 불변)과 원본에서 신뢰한 훅이 linked worktree 에서 `trusted` 로 통과하는 것을 확인했다(1차는 Move to 지시가 patch 파서에서 먼저 거부돼 4건이었고, 지시를 고친 2차에서 확인했다). **실모델 미검증**: 스키마에 어긋나는 출력을 서버가 막는지, 수정자·디자이너, 워커의 재개 turn, 셸 `mv` 에 대한 훅 차단, reconcile 조회, 불명 상태 복구. 상세는 `references/codex-app-server.md` 의 검증 범위.
- 진행 중인 피처의 세션은 backend 를 바꿔도 옮겨 가지 않는다(`SESSION_BACKEND_MISMATCH` / `WORKER_SESSION_MISMATCH`). 상태·중단 코드·수리 절차는 `.claude/skills/feature/references/codex-app-server.md`.

| 역할 | 모델·effort 설정 | CLI (기본 설정) | 하는 일 |
|---|---|---|---|
| **오케스트레이터** | (설정 없음 — interactive Claude Code 세션의 모델) | claude 대화 세션 | 요구 해석, 설계 문서·구현 문서 초안 작성, 최종 테스트 |
| **디자이너(설계 수정)** | `DESIGN_REVISION_MODEL` / `DESIGNER_EFFORT` | claude 비대화형 문서 수정 (`run_edit_role DESIGNER`) | 검증자가 BLOCK 한 합의 문서(design/implementation/approach)만 수정. 초안은 쓰지 않는다 |
| **검증자** | `VALIDATOR_MODEL` / `VALIDATOR_EFFORT` | 읽기 전용 (codex `--sandbox read-only` / claude `--tools Read,Grep,Glob`) | 설계·구현 문서에 "지금 구현을 시작하면 안 되는 최소 사유"가 있는지만 판정. 설계 개선자가 아니라 게이트 |
| **워커** | `WORKER_MODEL` / `WORKER_EFFORT` | 편집 (codex `--sandbox workspace-write` / claude `acceptEdits`) | 합의된 구현 문서대로 구현. 문서에 없는 동작 분기는 만들지 않고 `DOC_GAP`/`USER_DECISION`으로 되돌린다 |
| **리뷰어** | `REVIEWER_MODEL` / `REVIEWER_EFFORT` | 읽기 전용 (claude / codex 어느 쪽이든) | 구현 병합 게이트. "지금 verify 로 가면 안 되는 최소 사유"가 있는지만 판정(APPROVE/REQUEST_CHANGES). 코드 개선자가 아니다 |
| **수정자** | `FIXER_MODEL` / `FIXER_EFFORT` | 편집 (claude / codex 어느 쪽이든) | `FIX_CODE` 이슈의 required_outcome 만 구현. 리뷰어 역할·범위 밖 리팩터링 없음. (사용자 지시 시) 커밋 |

제어권은 항상 오케스트레이터 세션 하나에만 있다. 나머지는 전부 비대화형 하위 실행이다.

## 파이프라인

```mermaid
flowchart TD
    P0["Phase 0 · 오케스트레이터\nfeature-run.sh --new → 요구 원문(request.txt)\n+ 설계 계약 초안(contract-draft.toon). 모호하면 사용자에게 질문"] --> P1
    P1["설계 합의 (러너)\n검증자 검토 ↔ 디자이너 ACCEPT/REJECT\nPASS + blocking 0건까지"] --> P15
    P15["구현 계약 (러너가 NEED_DOCS 반환)\n--contract-draft 초안에 implementation(무엇)\n+ approach(어떻게, REQUIRED/DELEGATED)\n+ units(기능 단위 분할) 작성\n→ 검증자와 같은 루프로 합의"] --> P2
    P2["구현 (러너) — 구현 단위 직렬 실행\nFeature 당 단일 Worker 세션(--session-id → --resume)이 unit 턴을 이어 감\nunit 턴마다: 구현(material contract 는 그대로, local expression 은 워커가 선택)\n→ targeted test(실패 시 같은 세션에 unit 범위 수정→재테스트)\nunit 별 리뷰 없음. Unit N 완료 전에는 N+1 시작 안 함. 병렬 없음. 다음 unit 시작 권한은 러너만"] --> P3
    P3["리뷰 수렴 (러너)\n리뷰어 게이트(읽기 전용) → 수정자는 FIX_CODE 만\nRound 2 는 종결 검토. APPROVE + 이슈 0건까지\n(선택) FAST_CHECK_CMD 설정 시 리뷰어 호출 직전마다 프로젝트 빠른 검사\n위반이면 리뷰어 0회 → 워커 수정 → 재검사"] --> P4
    P3 -.DOC_GAP → 사용자 결정 → review-gap 워커 → 리뷰.-> ESC
    P4["최종 검증 (러너)\n승인 지문 → TEST_CMD/LINT_CMD → 지문 재확인"] -->|통과| DONE["DONE → 오케스트레이터 보고\n(커밋은 사용자 지시 시 수정자에게 위임)"]
    P4 -->|실패| P2R["워커 1회 수정 → 재리뷰\n(MAX_TEST_RETRIES 회)"] --> P3
    P2 -.UNDECIDED(DOC_GAP/USER_DECISION) → 사용자 결정 → 같은 unit 워커.-> ESC
    P1 -.ASK_USER/교착/라운드 초과.-> ESC["사용자 에스컬레이션"]
    P15 -.ASK_USER/교착/라운드 초과.-> ESC
    ESC -.설계 blocker 전부에 사용자 답 → USER_RESOLVED, 설계 검증자 재호출 없음.-> P15
    ESC -.구현 문서 blocker 전부에 사용자 답 → USER_RESOLVED, 구현 문서 검증자 재호출 없음.-> P2
    P3 -.-> ESC
    P4 -.재시도 소진.-> ESC
```

### 왜 문서가 세 개인가

계약은 `.agent-work/feature-contract.json` 정본(canonical JSON) 하나다. 오케스트레이터는 `request.txt`(요구 원문, 불변)와 TOON 초안 `contract-draft.toon`(템플릿 `templates/feature-contract.toon`)만 쓰고, 러너가 시작 때 검사·수용한다. 사용자 결정은 append-only 원장 `decisions.jsonl` 의 USER_DECISION 이다. 계약의 자연어 값은 Concise English, 원문 인용은 그대로다.

- `request`·`design` 절: 왜·무엇을 만드는지(요구 수준). SRC(원문)·REQ(해석·NON_GOAL 제외)·amendments(요구 변경), DES(목표·API/데이터 계약·에러·동시성·불변식)·AC(수용 기준)
- `implementation` 절(IMP·TST): 무엇을 코드로 바꾸는지를 **material contract** 수준으로 — 변경·생성 파일(`changes` — 범위 projection 의 원천), 변경할 symbol 과 새 symbol, signature 와 input/output, 호출 관계, 재사용할 기존 symbol, 제거·대체되는 기존 경로, 호출 순서(상태 변경 순서 포함), 테스트할 observable behavior, 완료 뒤 성립하는 구조. 필요하면 함수 단위까지.
- `approach` 절(DEC): implementation 을 실제 코드로 옮기는 방법 중 **material decision** 을 결정한 레코드. 구현 결정 단위로 REQUIRED/DELEGATED 표시. REQUIRED 는 오직 material decision(외부 동작·API 계약, public/package 계약, 영속 데이터·정합성, transaction/lock/concurrency, 보안 경계, layer/객체의 책임 배치, REUSE/EXTEND vs 새 병렬 책임, sync/async, retry/fallback/cache/error semantics, 외부 호출 topology·횟수, 의미 있는 비용 특성, 새 production 구조물, 사용자·convention 이 직접 요구한 방식) 또는 사용자·convention 이 명시적으로 고정한 계약이다. DELEGATED 는 그 계약 안의 local implementation expression(private helper 추출 여부, local 이름, intermediate 유무, if/switch, for/stream, 동등 overload, 작은 local collection 표현)이다. 워커가 이를 convention → material contract → 직접 범위의 기존 표현 → 관용 표현 → 가장 단순한 구현 순으로 정한다. 참조 코드는 DEC 의 `evidence` 줄 범위로 인용해 러너가 워커 프롬프트에 직접 붙인다. reference 가 고정하는 것은 책임 배치·재사용 symbol·material control-flow·상태 invariant 이고 local 이름·helper 개수·줄 구조 같은 incidental expression 은 DEC 가 이유를 적지 않는 한 contract 가 아니다. `units` 절은 기능 단위 분할과 targeted test argv 다. 판정 예시는 `tests/solution-shape-cases.md`.

"무엇"만 적고 "어떻게"를 비워두면 워커가 제품·아키텍처 판단(책임 위치, 재사용 vs 병렬 구현, 호출 횟수, lock/retry 의미)을 스스로 한다. 그 뒤 어떤 단계도 그것을 결함으로 잡지 않는다. 반대로 helper·local 이름·iteration 까지 문서가 고정하면 검증자를 만족시키기 위한 불필요한 구조가 production 코드에 고착된다. 그래서 **합의 문서는 코드 diff 를 사전에 고정하지 않고 material implementation contract 를 고정한다.** 판정 문장: 두 구현이 request/design/conventions 를 모두 만족하고 외부 동작·책임 배치·재사용 경로·상태 의미·안전성·의미 있는 비용 특성이 동일하다면, 서로 다른 diff 가 나온다는 사실만으로 문서 공백이 아니다(검증자 `CODE_SPEC_GAP` 은 material 구현 계약 하나가 열린 경우만). 워커는 그 계약 안에서 저장소 관례에 맞는 가장 단순한 local 표현을 선택하되 새 responsibility/abstraction(standalone class·interface·repository·service·converter·shared helper·state/result/context 타입)을 임의로 만들지 않는다. material decision 이 비어 있을 때만 `DOC_GAP` 을 낸다. 리뷰어는 material 계약·명시 convention 위반을 동작이 같아도 `CONTRACT_VIOLATION` 으로, 단순 직접 구현으로 대체 가능한 새 standalone abstraction 을 `REDUNDANT_CODE` 로 잡는다. local 표현 차이는 문서에 적혀 있더라도 issue 로 만들지 않는다. 성공 기준은 "같은 문서 → 같은 제품/아키텍처/material contract → 각 워커가 저장소 관례 안에서 단순한 local 표현을 선택" 이다. "같은 문서 → 같은 AST" 는 기준으로 삼지 않는다. 모델별 profile·capability score 는 없다.

### 동작 분기 계약

워커가 요구에 없는 방어 분기·fallback·재시도·타입별 if를 임의로 늘리는 문제는 스타일 규칙이나 정규식 게이트로는 잡히지 않는다. 대신 approach DEC 의 `control_flow` 에 허용된 결정점을 열거한다. 대상은 외부 동작이나 상태 변경 결과가 갈리는 함수다. 선택 사항이며 모든 함수에 쓰지 않는다.

```
## `OrderService.process` 제어 흐름 [REQUIRED]
요구되는 분기:
- B1 / REQ-03: 주문이 없으면 NOT_FOUND 반환
- B2 / REQ-04: 이미 처리된 주문이면 현재 결과 반환
주 경로: 주문 조회 → 처리 실행 → 결과 저장 → 반환
금지: 위 목록에 없는 null 방어 분기 · 호환성 fallback · 재시도 · 타입별 if · boolean flag 흐름 제어
참조 구현: `src/order/ExistingOrderService.java:L40-L68`
```

- 워커는 절이 있는 함수에서 열거된 결정점만 구현한다. 문서에 없는 결정점이 정말 필요하면 구현하지 않고 `UNDECIDED`로 돌려보낸다. 소스에 분기 ID 주석은 금지다.
- 리뷰어는 계약 밖 결정점만 issue 로 낸다(`UNDECLARED_BEHAVIOR` — 절이 없는 함수라도 요구에 없는 외부 동작을 추가했으면 해당, `REDUNDANT_CONTROL_FLOW` — 같은 조건·결과의 반복이나 도달 불가 분기, `CONTRACT_VIOLATION` — 열거된 분기 누락). 정상 대응하는 분기는 출력에서 뺀다.
- 검증자는 이미 합의된 동작이 절에서 빠졌는지만 본다. 새 예외 상황을 발굴해 추가하라고 요구하지 않는다.
- 워커의 `UNDECIDED`는 두 종류다. `DOC_GAP`(제품 동작은 정해져 있는데 approach 에 그 분기만 빠짐)과 `USER_DECISION`(어느 계약에도 없는 제품 정책) 둘 다 사용자 판단으로 간다(kind 는 진단 정보). 사용자 답은 원장에, 동기화는 approach DEC(`resolved_gap_refs`)에 한다.

테스트는 계약의 TST 가 명시한 동작 계약을 검증하는 것만 쓴다. 작성 순서는 강제하지 않는다. 다만 테스트 편의를 위한 운영 코드 변경, 내부 호출·private 상태만 검증하는 테스트, 커버리지 숫자 목적의 테스트는 리뷰어가 `TEST_CONTRACT_GAP` issue로 올린다. 이미 합의된 외부 동작을 검증하는 추가 black-box 테스트는 계약에 이름이 없어도 issue 가 아니다. 커버리지 % 게이트는 없다.
설계가 먼저 굳어야 구현 문서 재작성 낭비가 없다. 구현 문서 검증 단계에서 설계 변경이 필요해지면
검증자·디자이너가 임의로 바꾸지 못하고 "설계 재합의 필요"로 REJECT 기록을 남긴다.

## 러너 — `scripts/feature-run.sh`

오케스트레이터(LLM)는 문서 작성과 사용자 질문만 하고 결정론적 제어는 러너가 맡는다.
`preflight → design → impl → worker → review → verify → done`을 연결하고 판단이 필요한 상태에서만 종료 코드로 돌아온다.
worker 이후는 항상 기존 그대로 review → verify 다. 모든 구현 단위가 끝난 뒤에만 진입하며 unit 사이에는 review/verify 가 없다.

| exit | status | reason |
|---|---|---|
| 0 | `DONE` | 승인 + 전체 테스트 통과 |
| 3 | `NEED_DOCS` | `DESIGN_MISSING`(request.txt + 설계 초안) / `IMPL_DOCS_MISSING`(`--contract-draft` 로 받은 초안에 구현 계약) / `CONTRACT_DRAFT_INVALID`(초안 거부 — 정본 불변) / `CONTRACT_INVALID`(정본이 단계 게이트 위반, 예: design 만 바꿔 downstream stale) / `DECISION_JOURNAL_INVALID`(새 원장 줄 오류): 오케스트레이터가 초안을 쓸 차례 |
| 2 | `NEED_USER` | `CONTRACT_TAMPERED`(정본 직접 수정·역할 호출 중 변경) / `DECISION_JOURNAL_TAMPERED`(원장 앞부분 변경) / `REQUEST_SOURCE_CHANGED`(request.txt 변경) / `DESIGNER_CANDIDATE_REJECTED`(디자이너 candidate 거부) / `UNIT_TEST_COMMAND_INVALID`(targeted test argv[0] 실행 불가) / `LEGACY_FEATURE_CONTRACT`(구 Markdown 피처 — 이전 런타임으로 끝내거나 `--new`): 자동 복구 없음, 사용자 결정 |
| 2 | `NEED_USER` | `UNDECIDED`(워커 DOC_GAP/USER_DECISION) / `REVIEW_DOC_GAP`(리뷰어 DOC_GAP) / `DOC_GAP_SOURCE_CHANGED` / `DOC_GAP_SCOPE_EXCEEDED` / `DOC_GAP_LOCATION_UNRESOLVED`: 구현 중 드러난 미결정 solution shape — 사용자 결정이 최종. gap 해결이 그 gap 과 연결되지 않은 unit 의 계약을 바꿨는지는 **지문을 고정하기 전에** 검사하므로, 멈춘 뒤 DEC 를 되돌리거나 `resolved_gap_refs` 를 보완하면 같은 체크포인트로 재실행된다. 답을 원장에 `link{kind:REVIEW_ISSUE|WORKER_GAP, key}` 를 단 scope=impl USER_DECISION 으로 append 하고 approach DEC 에 동기화하면 검증자·디자이너·impl 재합의 없이 워커 → 리뷰로 이어진다(`doc-gap-resume.json`) |
| 2 | `NEED_USER` | `ASK_USER` / `DEADLOCK` / `MAX_ROUNDS`(design·impl 합의): 사용자 결정이 최종. 마지막 리뷰의 **모든 blocker** 에 `link{kind:ESCALATION, key:<blocker id>}` 를 단 USER_DECISION 을 `decisions.jsonl` 에 append 하고 결정 내용을 초안으로 그 단계 절에 반영한 뒤 재실행하면 그 단계 검증자·디자이너 호출 0회로 다음 단계(design → impl, impl → worker)로 간다(`user-escalation-resume-<target>.json`, `USER_RESOLVED` — 검증자 PASS 아님). 답이 없거나 일부만 있으면 모델 0회로 다시 멈춘다 |
| 2 | `NEED_USER` | `TEST_RETRIES_EXHAUSTED` / `APPROVAL_STALE_REPEATED` / 범위·기준선(`SCOPE_*`, `FOREIGN_WORKTREE_CHANGE`) / 구현 단위(`UNITS_MANIFEST_CHANGED` / `UNIT_SCOPE_VIOLATION` / `UNIT_TEST_RETRIES_EXHAUSTED`) / `WORKER_OUTCOME_UNCERTAIN`(워커가 변경을 만든 뒤 유효 결과 없이 non-zero — 자동 재호출·원복 없음, 호출 전 tree 로 복구 후 재실행) / `DESIGNER_SCOPE_VIOLATION`(디자이너가 합의 문서 밖 source 를 변경 — 검증자로 넘기지 않고 fail-closed) |
| 2 | `NEED_USER` | `FAST_CHECK_RETRIES_EXHAUSTED`(프로젝트 빠른 검사의 규칙 위반이 워커 자동 수정 한도 뒤에도 남음 — 리뷰어 0회, 직접 고친 뒤 재실행하면 검사부터) / `FAST_CHECK_ERROR`(검사 실행 오류: 도구 누락·타임아웃·해석 불가 종료 코드·읽기 전용 위반 — 자동 수정 없음). 아래 "프로젝트 빠른 검사" |
| 2 | `NEED_USER` | `UNIT_CHECK_RETRIES_EXHAUSTED` / `UNIT_CHECK_ERROR` / `UNIT_CHECK_STALE_VIOLATION`(unit 별 정적 검사) · `RISK_VERIFY_RETRIES_EXHAUSTED` / `RISK_VERIFY_ERROR` / `RISK_VERIFY_NEEDS_USER`(리뷰 승인 뒤 위험도별 추가 검증 — 위험도 UNKNOWN·사람 확인 요구 포함). 아래 "검증 게이트" |
| 2 | `NEED_USER` | `REVIEW_ESCALATION`(구현 리뷰 `DEADLOCK`/`MAX_ROUNDS` — 합의 단계 에스컬레이션과 다른 상태): 리뷰 결정은 계약 결정이 아니므로 원장 `decisions.jsonl` 에 쓰지 않는다. 러너가 남긴 `review-escalation-resume.json`·템플릿에 이슈마다 `FIX`/`DISPUTE`(근거 필수)/`CONTRACT_CHANGE`/`STOP`/`ACCEPT_CURRENT`(리뷰 승인 없이 지금 코드 수용 — 전 이슈 함께) 를 적어 `--feature <id> --review-resolution <파일>` 로 넘기면 러너가 검증해 원장(`review-resolutions.jsonl`)에 수용하고, FIX 는 수정자부터·DISPUTE 만이면 리뷰어부터 새 attempt 로 잇는다 — 검증자·디자이너·완료 unit 워커 0회, 합의·unit 계약 지문 불변. `CONTRACT_CHANGE` 는 기존 재합의 경로. 잘못된 답·낡은 답·대기 중 source/계약 변경은 모델 0회로 거부(`REVIEW_RESOLUTION_INVALID`/`_STALE`/`REVIEW_CONTRACT_CHANGE_PENDING`/`REVIEW_RESOLUTION_TAMPERED`) |
| 2 | `NEED_USER` | `REVIEW_OUTPUT_INVALID`: 리뷰어 출력이 계약(스키마 → 버전 → origin/`fix_ref` → verdict 일관성)에 어긋남 — 승인도 수정 요청도 아니고 수정자는 호출되지 않는다. 원본·진단·입력 지문은 `reviews/invalid-review.json`. 그대로 재실행하면 리뷰어 0회로 같은 진단, 새 리뷰는 `--new-review-attempt` 로만 |
| 2 | `NEED_USER` | `UNIT_CONTRACT_IMPACT_REQUIRED`(전역 입력 변경·스냅샷 없는 과거 unit·해석 불가 references — `unit-contract-impact.json` 으로 영향 unit 확정. 확정 파일은 러너가 내준 `target_fingerprint`(판단 당시 계약 지문)를 들고, 확정 뒤 계약이 또 바뀌면 적용되지 않고 다시 멈춘다) / `UNIT_CONTRACT_STALE`(완료 확정·review/verify/DONE 진입 직전에 계약 변경이 드러남 — 재실행하면 stale unit 부터 변경 계약으로 다시 돈다) |
| 1 | `ENV_ERROR` | CLI·환경 오류(결과 JSON 자체가 없는 CLI 실패 포함 — codex resume 이면 marker 가 남아 다음 실행도 모델 0회로 멈춘다) |

`DONE` 뒤 별도 명령 `--feature <id> --finalize`(사용자 승인 뒤에만, 아래 "사용")의 종료 코드는 0 `FINALIZED`(또는 already finalized) / 2 `FINALIZE_CONFLICT`·`FINALIZE_MERGE_FAILED`·`FINALIZE_MERGE_UNVERIFIED`·`APPLY_INCOMPLETE`·`APPLIED_CLEANUP_INCOMPLETE`(사용자 확인) / 1 거부·오류(원본·worktree 불변) 다.
`ACCEPT_CURRENT` 가 수용되면 러너가 모델 없이 최종 검사만 돌려 통과 시 exit 0 `USER_ACCEPTED_UNAPPROVED`(DONE 아님 — 리뷰 미승인·사용자 수용)로 끝나고, 실패·수용 뒤 변경은 수정 턴 없이 `USER_ACCEPTANCE_VERIFY_FAILED`/`USER_ACCEPTANCE_STALE` 이다. 원본 반영은 사용자 지시 뒤 `--feature <id> --apply-unapproved --plan` → `--apply-unapproved`(병합 결과가 검사한 tree 와 다르면 `--accept-merge <tree>`)이고 결과는 `APPLIED_UNAPPROVED`(worktree 보존). 절차는 `references/done-finalize.md` 의 "사용자 수용".

`DONE` 뒤 worktree 를 고친 피처의 재승인 명령 `--feature <id> --reapprove`(사용자 승인 뒤에만, 유료 리뷰어 호출)는 사전 판정 거부·worktree 없음·인자 조합 위반이면 1(run-state DONE 불변), 승인 지문이 이미 유효하면 0(모델 호출 0회)이고, 판정을 통과하면 review 부터 위 표의 종료 코드로 끝난다. 절차는 `references/done-finalize.md` 의 "DONE 이후 재승인".

재실행은 항상 같은 명령. 러너는 `run-state.json`(임시 파일 + `mv` 원자 교체)의 stage 힌트를 실제 산출물과 교차 확인해 재개 지점을 고른다. 대조하는 산출물은 합의 PASS 파일(또는 합의 에스컬레이션의 유효한 사용자 수리 `user-escalation-resume-<target>.json`), `worker-result.json` + `units/<id>/done.json`, `approved.fingerprint` 다.
러너는 스크립트다. 자동 루프는 (리뷰 이슈 → 수정 → 재리뷰)와 (테스트 실패 → 워커 1회 수정 → 재리뷰 → 재테스트) 둘뿐이다. 구현 단위 안의 (targeted test 실패 → unit 범위 수정 → 재테스트)와 리뷰 전 프로젝트 빠른 검사의 (규칙 위반 → 워커 수정 → 재검사 → 리뷰)는 두 번째와 같은 형태·같은 한도다(빠른 검사의 실행 오류는 자동 수정으로 보내지 않는다). Unit 정적 검사 위반은 unit 수정 턴에, 위험도별 추가 검증 위반은 최종 테스트의 워커 수정에 실려 가므로 새 루프가 아니다. 그 밖의 막힘은 즉시 사람에게 반환한다. 여기에 더 똑똑한 복구는 일부러 넣지 않았다.

### 구현 단위(implementation unit) 직렬 실행

큰 feature 를 워커 한 번에 맡기면 후반부로 갈수록 conventions 가 밀린다. 기존 utility/predicate 재구현, `a == X || a == Y || a == Z` 나열, 불필요한 if/else, 기존 책임 배치와 다른 구현이 누적된다. 작은 기능 범위에서는 워커가 컨벤션을 잘 따르므로 **설계는 feature 전체를 한 번만 합의하고 코드 작성만 unit 크기로 자른다.** 워커 모델은 그대로 둔다.

- 계약의 `units` 절은 implementation·approach 절이 확정된 뒤 그 범위를 **기능 단위**(접수+담당자 지정 / 환불 요청+상태 조회 / …)로 자른 것이다. 레이어(Repository/Service/Controller)로 나누지 않는다. 같은 파일을 여러 unit 이 순차 수정해도 된다. impl 합의의 입력이라 바꾸면 impl PASS 가 무효가 된다. 러너가 워커 진입 때 정본에서 projection `implementation-units.json`(unit 별 scope·argv)을 만들고 `implementation-units.lock.json` 으로 확정한다(손편집·lock 불일치는 사람에게). targeted test 는 셸 문자열이 아니라 argv 다.
- 러너는 배열 순서대로 직렬로만 돈다. Feature 전체를 **하나의 Worker 세션**(claude 라우팅: 최초 `--session-id`, 이후 `--resume`; 저널 `worker-session.json` 이 cli·모델·effort·규칙 지문·세션 ID 를 고정 — 불일치 시 자동 resume·자동 fresh 없이 중단)이 unit 턴으로 이어 간다 → unit 턴마다 targeted test(다음 unit 이 깨진 코드 위에 쌓이지 않게 하는 장치, 실패 시 같은 세션에 unit 범위 수정 → 재테스트) → `units/<id>/done.json`. unit 별 리뷰·수정자·설계는 없다. 컨벤션·설계 일치 판정은 모든 unit 뒤의 기존 전체 review 한 번이 맡는다. **완료 판정은 unit JSON 해시만 보지 않는다** — 러너는 unit 마다 계약 closure(unit 레코드에서 참조를 따라간 레코드·결속 사용자 결정 — `local.json`, 전역 입력 — `global.json`)를 최초 워커 호출 직전에 스냅샷하고(`units/<id>/contract/`), ① 완료 체크포인트를 건너뛰기 전 ② 과거 워커 결과로 테스트부터 재개하기 전 ③ `done.json` 확정 전 ④ review/verify/DONE 진입 전에 같은 지문을 대조한다. 계약이 바뀐 unit 만 stale 이 되어 워커가 `[UNIT TURN]`(kind=FIRST\|RESUME — 러너 상태로 결정)·`[CHANGED CONTRACT]`(레코드 ID·필드 diff compact JSON, `units/<id>/changed-contract.diff`)를 받아 기존 구현을 다시 대조하고 targeted test 를 통과해야 새 `done.json` 이 생긴다. 다른 unit 만 가진 레코드가 바뀌면 앞 unit 의 완료는 유지된다. 전역 입력만 바뀐 경우처럼 영향 unit 을 코드가 정할 수 없으면 추가 LLM 분석 없이 `UNIT_CONTRACT_IMPACT_REQUIRED` 로 멈춘다. unit scope 는 전체 범위의 부분집합이다. write-set 검사를 전체 범위·unit 범위 두 번 통과해야 한다(원복 없음). 병렬·DAG·우선순위·worker pool 은 넣지 않았다. 세션이 임계치(`WORKER_SESSION_ROTATE_INPUT_TOKENS`, 창 크기를 알면 `context_last_turn / context_window ≥ WORKER_SESSION_ROTATE_CONTEXT_RATIO`(기본 0.8), 모르면 고정 임계치 기본 1,000,000; 실측이 없으면 `input_per_turn` 근사를 쓰고 그 사실을 로그에 남긴다; claude·codex 모두)에 닿으면 unit 완료 직후에만 `worker-handoff.json`(스키마·계약 지문·git tree 검증)을 거쳐 fresh 세대로 교체한다 — 논리적 워커는 하나, 물리적 CLI 세션만 결정론적으로 바뀐다.

워커 세션 교체 기준은 backend 마다 다르다(판단은 unit 완료 직후와 모든 unit 완료 뒤 후속 워커 호출 직전, 모델 호출 0회).

- claude CLI·codex 워커: 종전 그대로 — 그 unit 에서 이 실행이 부른 마지막 워커 호출 한 행의 `context_last_turn`(없으면 `input_per_turn` 근사)을 비율·고정 임계치와 비교한다.
- native Agent 워커: 그 unit·현재 세대·현재 Agent 의 **모든** 워커 호출 행의 `context_peak`(호출 안 본 모델 호출 컨텍스트의 최대값, 없으면 `context_last_turn`)을 본다. 어느 행이든 비율(창 크기를 알 때 — native 런타임은 노출하지 않는다)·고정 임계치(`WORKER_SESSION_ROTATE_INPUT_TOKENS`)·native 절대 상한(`WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS`) 중 하나를 충족하면 다음 unit 부터 새 Agent 로 교체한다. 앞선 호출(예: test-fix 전 워커 턴)이 초과했다가 마지막 호출에서 줄어도 증거가 남는다. 관측값이 하나도 없으면 판단을 보류하고 세션을 유지하며, 마지막 unit 뒤에는 그 자리에서 교체하지 않는다(아래 후속 경계에서 다시 본다).
- 후속 경계: 모든 unit 이 끝난 뒤 verify-fix·check-fix·review-gap 워커 호출 직전에 같은 기준을 다시 본다(native 는 마지막 unit 의 행과 unit 밖 행, claude CLI·codex 는 마지막 워커 호출 행). 그 지점의 기존 게이트가 결속한 tree(승인 지문·doc-gap 체크포인트·unit 완료·수정자·이전 수정 턴의 after tree)가 현재와 같을 때만 교체하고(`worker-handoff.json` version 2), 아니면 사유를 로그에 남기고 세션을 유지한다. 새 세대의 첫 후속 호출은 구현 문맥 전문을 받는다.
- `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS`: native 워커 전용 절대 상한, 기본 400000(교체는 unit 경계에서만 일어나므로 다음 unit 이 자랄 여유를 남기고 요청마다 다시 읽는 캐시 컨텍스트를 줄이는 값 — 실측 최적값은 아니고 아래 비용 비교 실험으로 확인한다). 0 은 이 상한만 끈다(고정 임계치·비율은 그대로, 전체 비활성은 `WORKER_SESSION_ROTATE_INPUT_TOKENS=0`). `config.sh` 에 이 줄이 없어도 400000 이고, 0 이상의 정수가 아니면 워커 호출 전에 `env_error` 로 멈춘다.
- 비용 기반 교체(선택) — `WORKER_SESSION_ROTATE_POLICY`: `threshold`(기본, 위 규칙만 — 종전 동작) / `cost`. `cost` 는 위 규칙의 결과가 '유지'인 같은 경계(위 판단·재평가·후속 경계, 같은 게이트 뒤)에서만 관측값으로 한 번 더 비교한다(모델·LLM 호출 없음). 위 규칙이 교체하면 비용은 보지 않는다. C = 현재 세대의 마지막 컨텍스트, F = 세대들의 첫 요청 컨텍스트(native 행의 `context_first_turn`), E = 세대별 첫 완료 unit 의 재탐색 증가분, R = 남은 unit × 완료 unit 당 워커 호출 수, 단가 = 관측 모델의 Claude 가격표 캐시 읽기와 관측한 5분/1시간 분할의 캐시 쓰기 실효 단가. 새 세션은 상한(F_max + E_max), 남은 호출은 하한(R_min)으로 잡아 `R_min × (C − F_max − E_max) × 읽기 > (F_max + E_max) × (쓰기 − 읽기) × (1 + WORKER_SESSION_ROTATE_COST_MARGIN, 기본 0.5)` 이고 현재 세대 호출이 `WORKER_SESSION_ROTATE_MIN_CALLS`(기본 3) 이상일 때만 교체한다. 값이 하나라도 없으면(가격표에 없는 모델·분할 미관측·codex/CLI 워커처럼 세대·F 가 없는 행 포함) 유지한다. 판단마다 `.agent-work/worker-rotation-decisions.jsonl` 에 입력·범위·가정·유지/교체 추정·결과가 남고, 비용 교체는 rotations 에 `reasons: ["cost"]`·`cost_decision` 으로 기록된다. 실제 다음 세대 비용은 보고서의 `by_worker_generation` 으로 본다. 세 설정은 워커 계약 지문에 들어가지 않아 바꿔도 진행 중 세션이 끊기지 않고, 형식이 틀리면 워커 호출 전에 `env_error` 다. 추정은 예상이며 절감을 보장하지 않는다.
- 경계 재평가: unit 완료(done.json)와 경계 판단 사이에 러너가 중단되면, 다음 unit 을 시작할 때(그 unit 에서 세션이 아직 쓰이지 않았을 때) 직전 unit 의 증거로 같은 판단을 다시 한다. 기존 세션 전제(계약 지문, 그리고 요청 발행과 같은 native 원장 검사 — 형식·모델·effort·project_root·agent 정의 해시·부모 세션)를 먼저 검증하고(원장을 은퇴시키는 교체 직전에도 같은 검사를 한다), 이관 기준 tree 는 직전 unit 완료 시점에 기록된 것(`units/<id>/done-tree.json`, 없으면 저널의 완료 기록)만 쓴다 — 둘 다 없으면 교체하지 않는다.
- native 교체는 `worker-session.json` 의 `rotations` 배열에 기록된다(세대·unit·Agent·충족 사유·임계치·관측값·경계 종류·설정 출처 `thresholds_source`). claude CLI·codex 교체는 기록하지 않는다. 세 교체 설정의 출처(env/config/default)와 읽은 config.sh 경로는 교체 로그에도 남는다.
- **워커 규칙 원문의 재전달 경계**: 같은 세션을 잇는 턴이라도 ① 러너 (재)실행 뒤 첫 워커 턴 ② 작업 단위가 바뀌는 턴(새 unit 의 첫 턴, unit → verify worker-fix / review-gap) ③ 직전 워커 호출의 이벤트 로그에서 컨텍스트 압축이 관측된 다음 턴에는 `core_rules.md` + 현재 worktree 의 `conventions.md` + `WORKER_SKILLS` 원문을 `[RULES RECHECK]` 블록으로 다시 싣는다(최초 턴의 블록을 모델 기억만으로 신뢰하지 않는다). 같은 unit 의 test-fix 반복 같은 그 밖의 턴은 짧은 필수 불변식 + 규칙 원문 경로만 받는다. handoff 뒤 fresh 세대는 종전대로 최초 턴 전문이다. 재전달은 프롬프트 본문일 뿐이다 — 세션·저널·handoff·계약 지문·Shell 게이트의 의미는 바뀌지 않고, 규칙이 바뀌었다는 이유로 fresh 세션을 만들지 않는다(규칙 변경은 기존 `WORKER_SESSION_MISMATCH`/`UNIT_CONTRACT_IMPACT_REQUIRED` 게이트가 그대로 멈춘다). 전달 범위는 `live.log` 의 `워커 규칙 전달 … full|short, N bytes` 줄로 확인한다.
- 재실행은 첫 미완료 unit 부터(완료 체크포인트 + spec 지문 대조). 모든 unit 완료 후 **기존 전체 review 와 verify(TEST_CMD/LINT_CMD)를 그대로** 수행한다. unit gate 는 조기 품질 장치이고 최종 승인은 이 전체 review 가 한다.

## 신뢰성 장치

- **수렴 강제**: PASS/APPROVE는 스키마 검증된 JSON 파일로만 인정. 이슈 0건과 동시일 때만 통과
  (판정과 이슈 목록이 모순이면 스크립트가 거부). 동일 이슈가 내용 변화 없이 2라운드 반복되면 교착으로
  판정하고 멈춘다.
- **검증자는 게이트다**: BLOCK은 여섯 가지 입장 조건(요구·결정·계약 위반, 근거 제시, 명시 계약과 다른 결과·보안·영속 데이터·구현 불가 영향, 이번 변경이 만들거나 활성화, 지금 결정 없이는 진행 불가, 정확한 위치)을 모두 만족할 때만 등록된다. 검증자는 최소 불변식만 요구하고 클래스·어노테이션·SQL을 처방하지 않는다. 기존 결함은 이번 피처가 악화시킬 때만 막는다. 파이프라인 운영(git 기준선·지문·테스트 순서)은 러너가 책임지므로 문서 blocking 사유로 삼지 않는다.
- **근거는 스키마와 러너가 강제한다**: blocker마다 증거 유형(`DIRECT_MISMATCH` 문서 대조 / `REACHABLE_FAILURE` 실행 경로 / `UNDECIDED_CHOICE` 순수 정책 미결정)에 맞는 필드가 있어야 하고 사용하지 않는 필드는 비어 있어야 한다. `consensus-loop.sh`가 조건부 필수·상호 배제·id 유일성을 검사하고 어긋나면 검증자 응답 오류로 중단한다.
- **Round 2는 종결 검토다**: Round 1은 입장 조건을 만족하는 문제를 전부 낸다. Round 2부터는 직전 이슈의 해결 여부와 직전 수정이 만든 직접 회귀만 다룬다. 러너는 blocker의 `origin`(UNRESOLVED_PREVIOUS / REVISION_REGRESSION / NEWLY_EXPOSED_BY_REVISION)과 연계 필드(직전 이슈 id, 스냅샷 대비 실제 바뀐 문서)를 대조한다. "라운드당 N건" 같은 페이지네이션은 없다.
- **ASK_USER 분리**: 문서 재작성으로 풀리지 않는 문제(허용 범위 밖 공용 컴포넌트 수정, 제품 정책 선택)는 디자이너를 거치지 않고 `user_question`·`options`를 그대로 사용자에게 전달한다.
- **합의 에스컬레이션의 사용자 결정은 최종이다**: `ASK_USER`·`DEADLOCK`·`MAX_ROUNDS` 로 멈추면 합의 루프가 마지막 실제 리뷰(경로·내용 해시·blocker 사본)와 발생 시점 지문을 `user-escalation-resume-<target>.json`(`WAITING_USER`)에 남긴다. 사용자가 그 리뷰의 모든 blocker 에 `link{kind:ESCALATION}` USER_DECISION 답(선택·수용·기각 모두 같은 형식, 발생 뒤 append 한 줄만 인정, 빈 답·`<답>` 플레이스홀더·다른 scope·다른 key·그 blocker 와 다른 질문 문구 불가)을 달면(`ASK_USER` 는 선택을 그 단계 절에도 반영해야 한다 — 절이 발생 시점과 같으면 수리되지 않는다) 재실행은 `USER_RESOLVED` 로 수리하고 **같은 단계의 검증자·디자이너를 다시 부르지 않는다** — 검증자가 사용자 결정을 다시 심판하지 않는다. `USER_RESOLVED` 는 검증자 `PASS` 가 아니다: `consensus-<target>.json` 은 PASS 가 되지 않고 리뷰 JSON 의 BLOCK 도 그대로이며, 다음 단계의 게이트(design 수리 뒤 impl 합의, 코드 리뷰, verify)는 그대로 돈다. 우회는 좁다 — 대기 중 request 절·conventions·(impl) design 절·범위(changes·units)·원장 기존 줄이 바뀌었거나 계약 버전이 달라졌으면, 또는 수리 뒤 계약·결정을 또 바꿨으면 체크포인트는 `SUPERSEDED` 가 되고 Round 1 부터 재합의한다. impl 을 사용자 수리로 통과한 뒤 워커·리뷰어가 DOC_GAP 을 내면 기존 `doc-gap-resume.json` 경로가 그 수리를 밑바탕(`base_kind=USER_RESOLVED`)으로 이어받는다.
- **디자이너는 처방을 복사하지 않는다**: blocking issue를 5단계(요구 근거, 이번 변경 관련, 도달 가능한 경로, 지금 결정 필요, 불변식만 요구)로 판정해 REJECT한다. ACCEPT해도 위반된 불변식만 문서에 반영한다.
- **검증자는 문서를 믿지 않고 대조한다**: 문서의 사실 주장("X 는 변경 불필요", "기존 구현 없음")은 확인 대상이다. 검증자는 ① 적용되는 `conventions.md` 명시 규칙과의 직접 충돌(동작이 같아도 BLOCK) ② 요구·확정 결정·기존 필수 계약에 근거 없는 새 제품 동작 ③ 변경 대상 함수·쿼리·서비스의 직접 호출부·피호출부 ④ 새 responsibility boundary 의 탐색 근거를 독립적으로 확인한다. 탐색은 변경 대상과 직접 의존까지이고, 확정적인 계약 위반만 막는다 — 필수 파생 기술 변경·helper/지역 변수 같은 표현 차이·스타일 선호는 대상이 아니다. 같은 세 가지(요구 출처·컨벤션 대조·실제 코드 경로)를 오케스트레이터도 material decision 에 한해 문서 작성 전에 확인한다(SKILL.md Phase 0 4번).
- **검증 계약 버전**: 검증자 프롬프트·스키마·러너 검사 중 하나라도 바꾸면 `scripts/lib/runtime.sh`의 `VALIDATOR_CONTRACT_VERSION`을 올린다. 러너가 다른 버전의 이전 PASS를 자동 무효화하므로 `--new` 없이 재실행하면 된다.
- **리뷰어는 병합 게이트다**: issue 는 여섯 가지 입장 조건을 모두 만족할 때만 등록된다. 이번 diff 가 만든 문제, 아홉 category 중 하나, 증거 유형에 맞는 근거, verify 전에 반드시 해결(`UNDECIDED_APPROACH` 는 동작이 맞아도 예외), 기존 결함·장래 개선이 아님, 정확한 위치다. 명명·포맷·선호 리팩터링·정상 대응 분기·`delegated_choices` 보고 누락은 issue 가 아니다. `required_outcome` 은 결과만 적고 기법을 처방하지 않는다. `impl-review-loop.sh` 가 증거 필드(`DIRECT_MISMATCH` / `REACHABLE_FAILURE` / `SEMANTIC_REDUNDANCY`), action 별 필드(`FIX_CODE` / `DOC_GAP` — 리뷰어는 사용자 질문을 만들지 않고, 정책 선택 여부는 재합의 때 문서 검증자가 판정한다), id 유일성, Round 2 `origin`(UNRESOLVED_PREVIOUS / FIX_REGRESSION / NEWLY_EXPOSED_BY_FIX)과 참조 대상(직전 이슈 id, 수정 diff 에 실제로 바뀐 파일)을 강제한다. 리뷰 diff 는 HEAD 가 아니라 기준선 tree(`worker-baseline.tree`) 대비다. 이 tree 는 러너가 워커 진입 직전에 기록하므로 피처 이전의 미커밋 변경은 이번 작업으로 취급되지 않는다. 수정 diff 는 라운드마다 작업 트리를 git tree 객체로 찍어 정확히 잘라낸다.
- **리뷰 Round 2 도 종결 검토다**: 직전 이슈의 해결 여부와 수정자가 만든 직접 회귀만 다룬다. 동일 이슈가 내용 변화 없이 반복되면 두 번째 수정자를 부르지 않고 `DEADLOCK` 으로 멈춘다(사용자 리뷰 결정 `REVIEW_ESCALATION` — 위 표). `DOC_GAP` 은 수정자를 거치지 않고 문서 단계로 간다. 리뷰어에게 주는 지시(프롬프트·스키마)가 바뀌면 `scripts/lib/runtime.sh`의 `REVIEWER_CONTRACT_VERSION`을, 지시는 그대로이고 루프 검사기만 고쳤으면 `REVIEW_CHECKER_VERSION`을 올린다 — 검사기 버전이 바뀌면 저장된 무효 출력뿐 아니라 승인 캐시(`review-impl.json` 의 `checker_version`)도 그대로 재사용되지 않고 새 검사기로 로컬 재검증(모델 0회)된 뒤에만 쓰이며, 무효로 판정되면 새 attempt 로 리뷰한다. 승인 캐시는 작업 트리 지문뿐 아니라 승인 당시 리뷰어가 읽은 계약 문서 지문(`contract_docs_sha256` — 계약 정본 canonical + 원장 USER_DECISION + worktree `conventions.md` 내용, 없으면 `ABSENT`)에도 묶인다 — 코드가 그대로여도 계약이나 컨벤션이 바뀌면(재합의, 컨벤션 생성·삭제 포함) 과거 APPROVE 를 재사용하지 않고 새 attempt 로 리뷰한다(DISPOSITION 줄만 늘어난 것은 영향 없음, 옛 포맷(`REVIEW_CHECKPOINT_VERSION` 3 이하) 체크포인트는 재리뷰). 리뷰 출력은 스키마 파일 전체(required·enum·minItems·minLength·정의되지 않은 필드)로 먼저 검사한다.
- **수정자는 수정자다**: `FIX_CODE` 이슈의 required_outcome 만 구현하고 새 문제를 찾거나 무관한 리팩터링을 하지 않는다. 잘못된 이슈는 코드 대신 러너가 준 라운드별 disposition 파일에 REJECT 로 남긴다(러너가 검증해 원장에 DISPOSITION 으로 붙인다). `OUT_OF_SCOPE_CHANGE` 는 수정자에게 가지 않는다. 범위 밖 변경은 자동 원복하지 않고 현재 상태를 보존한 채 러너가 `FOREIGN_WORKTREE_CHANGE` 로 사용자에게 반환한다. 되돌릴지 보존할지는 사용자가 결정한다. 같은 working tree 의 다른 세션 변경일 수 있고 `pre_bash_guard` 가 `git restore`/`checkout --`/`reset --hard` 를 차단한다. 워커·수정자는 git index 조작(add/reset/stash/restore --staged)이 금지된다. codex 훅의 정규식에 더해 러너·루프가 호출 전후 index 지문(`git ls-files --stage`)을 비교해 바뀌었으면 자동 복구 없이 중단한다(결과 기준 차단). 관련 테스트만 필터로 돌리고 전체 스위트는 verify 단계가 한 번 돌린다.
- **승인 독립성**: 리뷰 세션(`reviewer`)과 수정 세션(`fixer`)은 절대 합치지 않는다.
- **판정 격리**: 합의 루프는 사실과 계약만 공유하고 판단 과정은 넘기지 않는다. 검증자는 호출마다 fresh 세션이고, 수정 뒤 종결 검증자가 받는 것은 직전 blocker 의 구조화된 주장·증거(`reviews/prev-blockers-*.json` — 증거 위치·reachable_scenario·impact·최소 불변식, 자유 서술 `why_blocks_now` 제외)와 실제 계약 diff(레코드 ID·필드)뿐이다. 검증자는 원장 원본도 받지 않는다 — 러너가 그 단계 scope 의 USER_DECISION 만 추린 `[USER_DECISIONS]` 블록을 준다. 디자이너의 ACCEPT/REJECT 사유는 검증자에게 전달되지 않으므로, 디자이너가 REJECT 한 이슈를 검증자가 독립적으로 다시 성립한다고 보면 DEADLOCK 으로 사용자에게 간다. 디자이너는 blocker 의 구조화된 필드만 받고(`reviews/designer-input-*.json`) 세션은 stage 단위로 이어간다.
  마지막 APPROVE 이후 코드가 한 줄이라도 바뀌면 재리뷰 없이 파이프라인을 끝내지 않는다.
- **설계 모호성은 질문으로**: 추측 금지. 사용자 질문/답변은 원장 `decisions.jsonl` 에
  USER_DECISION(`scope` design|impl, `question`, `answer`) 한 줄로 append 되어 디자이너·수정자 처분(DISPOSITION — 러너가 붙인다)과 구분 추적된다.
  scope 는 질문이 발생한 단계가 아니라 **그 결정이 처음 영향을 주는 단계**다 — 요구·외부 동작·design 절에 영향을 주면 어느 단계에서 나왔어도 `design`, 합의된 설계는 그대로이고 구현 수단(implementation·approach·units 절·범위)에만 영향을 주면 `impl`.
  늦게 나온 제품 요구는 request.txt 를 고치지 않고 초안의 `request.amendments` 에 AMD 로 append 하고(원문 보존, 어느 옛 규칙을 어느 범위에서 대체하는지 명시) scope=design 결정으로 기록한다 — 검증자는 이 두 근거가 함께 있을 때만, 그 범위에서만 뒤 요구를 기준으로 읽는다.
- **사용자 결정의 의존성 범위**: design PASS 지문은 `scope=design` 결정만, impl PASS 지문은 `scope=design`+`scope=impl` 결정을 본다.
  impl 합의 중 사용자가 검증자 요구를 기각해도 design PASS 는 그대로 재사용되고, impl 도 그 에스컬레이션의 모든 blocker 에 ESCALATION link 답이 있으면 재검증 없이 워커로 간다(위 "합의 에스컬레이션의 사용자 결정은 최종이다"). 에스컬레이션과 무관하게 추가한 `scope=impl` 결정은 기존처럼 impl 만 재검증시킨다(design 검증자 0회). `scope=design` 결정은 design PASS 와 impl upstream 지문을 함께 깨서 정상 design → impl 재합의를 거친다 — 옛 `doc-gap-resume.json` 으로 건너뛰지 않는다. 검증자에게 주는 결정 블록(`[USER_DECISIONS]`)과 지문은 같은 계약 명령의 출력이라 서로 어긋나지 않는다. 두 지문 모두 worktree `conventions.md` 내용을 포함하므로(없으면 고정 부재 표지) conventions 가 바뀌면 design·impl PASS 가 함께 무효화된다. request·design 절 변경은 기존처럼 design 부터 다시 돈다. 지문은 canonical 레코드에서 계산하므로 TOON 표현·key 순서·stage 상승·DISPOSITION 추가로는 바뀌지 않는다.
  원장 기록된 앞부분이 바뀌면 `DECISION_JOURNAL_TAMPERED`, 잘못된 새 줄은 `DECISION_JOURNAL_INVALID` 로 LLM 호출 전에 멈춘다. 지문 의미가 바뀌면 `CONSENSUS_CHECKPOINT_VERSION` 을 올린다.
- **워커 하위 Agent·백그라운드 차단(SH 강제)**: `run_edit_role` 이 `role=WORKER` 호출에만 claude `--disallowedTools "Agent,ScheduleWakeup"` + child 전용 환경변수(`CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`, `CLAUDE_CODE_DISABLE_AGENT_VIEW=1`), codex `exec`/`exec resume` 양쪽에 `-c 'agents.enabled=false'` 를 배열로 붙인다 — Codex App Server backend 에서는 그 워커 호출의 `codex app-server` 자식 프로세스 인자에만 `agents.enabled=false`·`features.multi_agent_v2=false`·`features.multi_agent=false` 가 들어가고(호출마다 프로세스가 따로라 다른 역할에 새지 않는다), 런타임이 그 프로세스의 유효 설정으로 적용을 확인하지 못하면 turn 을 보내지 않는다(`SendMessage` 는 막지 않음, 다른 역할·전역 codex 설정 불변, CLI 가 거부하면 그 호출은 실패 — 제한 없는 재실행 없음). claude 워커의 stream-json 은 `result` 이벤트가 정확히 하나일 때만 수용하고, 워커 세션 확정은 CLI rc 가 아니라 결과 검증(`worker_result_valid`) 뒤 `role_session_accept` 에서만 한다(무효 첫 턴의 대화는 잇지 않음). unit 미결정을 사용자가 해결하면 재개 프롬프트의 `[RESOLVED GAPS]` 에 ID·질문·답이 들어가고, 같은 ID·질문을 다시 내면 `RESOLVED_GAP_REPEATED` 로 멈춘다(자동 재시도 없음).
- **커밋 통제**: 워커는 커밋·푸시 불가(claude 훅 + codex 훅 이중 차단). 커밋은 사용자가 요청했을 때만
  오케스트레이터가 1회용 `ALLOW_COMMIT` 플래그를 만들고 수정자에게 위임한다. 푸시는 별도 지시와 `ALLOW_PUSH` 가 필요하고, 두 플래그는 이 프로젝트 저장소(피처 worktree 포함)의 커밋·푸시에만 쓰인다.
- **토큰 절약**: 역할별 세션 재사용(claude `--session-id`/`--resume`, codex 는 원장의 thread id 로 `thread/resume` — legacy_exec 는 `exec resume`)으로 라운드 간 저장소 재탐색을 없애고
  프롬프트 캐시를 살린다. 사용량은 `usage.jsonl`에 CLI invocation 한 번당 행 1개로 기록한다(아래 "usage telemetry").
- **역할별 규칙 전달**: 필수 `core_rules.md`는 워커에게만 주입하고 선택 `conventions.md`는 디자이너·검증자·워커·리뷰어·수정자 모두에게 주입.
- **실시간 관찰**: 두 루프의 판정, 상세 이슈, 참고사항, 디자이너 반영 결정을 `.agent-work/live.log`에 누적. 러너가 `feature-live` 뷰어 창을 스스로 연다(이미 열려 있으면 `.agent-work/.feature-live.lock/viewer.pid` 로 감지해 다시 열지 않음). 오케스트레이터는 직접 실행하지 않는다. 수동 관찰은 절대 경로 `"$(git rev-parse --show-toplevel)/feature-live"`.

## 구조

```
.claude/
├── settings.json                # claude 훅 등록
├── hooks/
│   ├── core_rules.md            # 워커에게만 주입되는 필수 구현 규칙 (프로젝트에 맞게 수정)
│   ├── inject_conventions.sh    # UserPromptSubmit: 선택적 프로젝트 규범을 세션당 1회 주입 (파이프라인 child 는 제외)
│   ├── compact_recovery.sh      # SessionStart(compact): 컨텍스트 압축 직후 복구 — 세션에 결속된 피처가 있으면 그 projection(scripts/feature-recovery.sh), 없으면 SKILL.md·references·conventions 재확인 지침(경로만, 본문 미주입 — child 는 제외)
│   └── pre_bash_guard.sh        # 지시 없는 커밋(ALLOW_COMMIT)·푸시(ALLOW_PUSH)·삭제(ALLOW_DELETE)·원복(ALLOW_RESTORE) 차단, 커밋·푸시 대상 저장소 결속, pgrep -f/pkill -f 차단
└── skills/feature/
    ├── SKILL.md                 # 진입 문서 — 필수 불변식·실행 명령·종료 상태 요약·"어느 참조 문서를 언제 읽는가" (압축 뒤에도 남도록 짧게 유지)
    ├── references/              # 상세 절차·계약 원문 — 해당 분기 직전에만 읽는다 (SKILL.md 가 시점을 지정, 러너가 [SKILL REFERENCE] 줄로 경로 안내 — 문서 작성 분기는 worktree conventions.md 경로도 같은 줄에)
    │   ├── phase0-design.md         # 최초 진입 / NEED_DOCS(DESIGN_MISSING): 사전 조건·worktree 초기화·request.txt·설계 초안(TOON) 작성
    │   ├── impl-docs.md             # NEED_DOCS(IMPL_DOCS_MISSING·CONTRACT_*): 구현 계약 초안(implementation·approach·units 절)
    │   ├── exit-states-resume.md    # NEED_USER 전 reason 의 행동·원장 link 답·재합의 우회 조건·체크포인트/지문 재개 규칙
    │   ├── done-finalize.md         # DONE 보고·finalize 승인/실행·커밋 경계
    │   ├── pipeline-contracts.md    # 구현 단위 직렬 실행·강제 규칙(역할 경계)·변경 소유권·세션/사용량 기록
    │   ├── native-agent.md          # exit 42 NATIVE_AGENT_REQUIRED: native Agent dispatch 절차·중단 코드
    │   └── codex-app-server.md      # Codex App Server backend: 호출 기록 상태·중단 코드(CODEX_TURN_* 등)·status/reconcile/discard 수리 절차
    ├── config.sh                # 사용자 설정 전용(모델/effort/CLI·backend/라운드 한도/프로젝트 명령/경로/알림) — 설치·업데이트가 덮어쓰지 않는다
    ├── bin/                     # Rust 런타임(git 무시 — install.sh 가 빌드·검증해 둔다): feature-contract(계약 명령) · feature-codex-app-server(Codex App Server 런타임) · runtime-manifest.json(SHA-256·대상·ABI·codec 출처)
    ├── prompts/                 # 역할별 페르소나 템플릿 (envsubst 변수 치환 — unit 워커·unit 테스트 수정·빠른 검사 위반 수정 포함)
    ├── schemas/                 # 검증자/리뷰어/워커 판정 JSON 스키마 + implementation-units
    └── scripts/
        ├── feature-run.sh       # 러너 — 단계 연결·재개 지점·종료 코드 (--feature <id> 로 전용 worktree 확정)
        ├── contract-impact.sh   # unit 계약 영향 확정·완료 체크포인트 현재성 게이트·--contract-impact 미리 보기 — feature-run.sh 가 source
        ├── check-fix-resume.sh  # 빠른 검사 수정 턴(check-fix) 재개 판정·수용 — feature-run.sh 가 source
        ├── unit-run.sh          # unit 실행·검증(run_unit — 워커 턴·Unit 정적 검사·targeted test·done.json) — feature-run.sh 가 source
        ├── feature-worktree.sh  # 피처 전용 worktree 부트스트랩(dirty 원본을 snapshot tree 로 materialize, 재실행 재사용) + finalize(B/O/F 3-way 무커밋 반영·archive·정리)
        ├── feature-patch.sh     # /feature-patch 페이지 빌드(finalize 전 worktree B→F 또는 finalize archive 의 feature.patch → .agent-work/feature-patch/<id>/) — 게시는 스킬이 한다
        ├── consensus-loop.sh    # 문서 합의 루프 — `design` | `impl` 인자 겸용, blocker 근거·Round 2 연계 검사
        ├── impl-review-loop.sh  # 구현 리뷰 수렴 루프 — 리뷰어 게이트, issue 근거·Round 2 연계 검사, 교착 감지 (리뷰어 호출 직전 프로젝트 빠른 검사 게이트)
        ├── review-output.sh     # 리뷰어 출력 계약 검사·무효 출력(REVIEW_OUTPUT_INVALID) 기록 — impl-review-loop.sh 가 source
        ├── fast-check.sh        # 프로젝트 빠른 검사 연결(선택, FAST_CHECK_CMD) — worktree 루트 실행·타임아웃·결과 구분(통과/위반/실행 오류)·읽기 전용 확인·실행 기록. 같은 엔진으로 Unit 정적 검사(UNIT_CHECK_CMD)·위험도별 추가 검증(RISK_VERIFY_CMD)도 실행한다
        ├── check-plan.sh        # 검사 계획(check-plan.json) 사전 전달 — fast-check.sh 가 source
        ├── codex-app-server.sh  # Codex App Server backend 연결부(로더가 source) — 모델 0회 사전 검사·재전송 차단 게이트·호출 기록·세션 원장·사용량 행, 직접 실행하면 status/reconcile/discard/preflight
        ├── feature-recovery.sh  # 압축 복구 projection(읽기 전용) — 세션에 결속된 진행 중 피처의 run-state·pending native 요청·이어가기·다음 허용 행동·참조 줄. compact_recovery.sh·hooks/precompact.sh 가 부른다
        ├── compact-policy.sh    # 조기 압축 설정 조회(status)·후보 검사(plan) — 읽기 전용, 설정을 쓰지 않는다
        ├── hooks/tool-output.sh # PostToolUse(Bash) 훅: feature-run.sh foreground 출력의 모델 표현만 결과 블록·필수 줄·검증된 원문 경로로 바꾼다(조건 불충족이면 원출력)
        ├── hooks/precompact.sh  # PreCompact 훅(설정 템플릿이 스킬 경로로 등록): 결속 피처의 상태 줄을 압축 요약에 남기라는 지침, 압축을 막지 않는다
        ├── post-run-report.sh   # DONE 뒤 사후 분석 보고서(post-run-report.json) — 비용·검증·실패 회고·규칙 개선 후보. 기존 기록 집계만(모델 호출 0회), 실패해도 DONE 유지
        ├── worker-invoke.sh     # run_worker(워커 1회 호출 + 사후 게이트) — feature-run.sh 가 source. tests/worker-regression.sh 가 같은 경로로 실제 워커를 부른다
        ├── worker-session.sh    # Feature Worker 세션 관리(세션 계약 지문·저널·handoff 회전) — worker-invoke.sh 가 source
        └── lib/                 # 런타임(스킬 코드 — 설치·업데이트가 갱신한다). 진입점은 bootstrap.sh 하나
            ├── bootstrap.sh     # 단일 로더 — 경로 초기화·필수 모듈 검사·config.sh 소유권 판정(source 전)·config.sh·모듈·브리지/App Server 연결·설정 가드
            ├── config-layout.sh # config.sh 소유권 판정(feature_config_runtime_lines) — 로더와 install.sh 가 같이 쓴다, 실행문 없음
            ├── runtime.sh       # 계약·포맷 버전 상수·JQ_PATH_DEFS·프롬프트/규칙 로더·tree 스냅샷·sha256/지문·JSON Schema 검사
            ├── runtime-artifact.sh # Rust 런타임 실행 파일의 경로(설치 루트 기준 절대 경로, PATH 조회 없음)·스테이징·manifest·검증(RUNTIME_ARTIFACT_INVALID) — install.sh·run-smokes 도 같이 쓴다
            ├── backend/
            │   ├── session.sh   # 세션 정책·claude 세션 인자/확정·codex 세션 어댑터·role_session_accept(레거시 codex 원장 확정은 legacy/codex-cli.sh 로 위임)
            │   ├── router.sh    # 역할 → CLI/backend 라우팅·run_readonly_json_role/run_edit_role(backend 별 구현으로 위임만)
            │   └── legacy/      # 명시했을 때만 쓰는 레거시 backend(기본값은 native·app_server) — 로더가 항상 source 한다
            │       ├── claude-cli.sh # claude_cli backend(CLAUDE_BACKEND=legacy_cli) — claude -p 실행 본문·워커 CLI 도구 제한
            │       └── codex-cli.sh  # codex_cli backend(CODEX_BACKEND=legacy_exec) — codex exec/exec resume 실행 본문·원장 확정
            ├── contract/
            │   ├── scope.sh     # feature-scope manifest·기준선 가드·CLI 종료 코드≠의미적 완료·결과/경로/범위 가드
            │   ├── unit.sh      # 구현 단위 manifest·unit 유효 계약 스냅샷·rolling implementation context
            │   ├── consensus.sh # 문서 합의 체크포인트 공용 정의
            │   └── review.sh    # 범위·승인·수정자 재개 지문·리뷰 계약 문서 지문·fix_ref·impl_approval_current·verify_approved_fingerprint
            ├── state/
            │   ├── escalation.sh # 합의 단계 사용자 에스컬레이션 수리 체크포인트·consensus_stage_accepted
            │   └── doc-gap.sh   # 구현 후 DOC_GAP 재개 체크포인트
            └── telemetry.sh     # usage.jsonl 기록·요금표·비용 추정·usage_summary

tests/
├── install-smoke.sh             # LLM 없이 git+jq 로 설치·러너·훅·리뷰 루프 연결 확인
├── smoke-runtime-loader.sh      # 런타임 로더 계약 — 설정 전용 config 로드·부작용 없음·구 설정(런타임 함수 정의·런타임 소유 대입) source 전 거부·오탐 없음(사용자 함수·여러 줄 문자열)·config/모듈 읽기 실패 거부·모듈 누락 거부·가드 유지·단독 진입 (LLM 호출 없음)
├── smoke-bash-guard.sh          # 메인 세션 Bash 가드 회귀 — 커밋·푸시 개별 승인·복합 명령·다른 저장소 대상·대상 미확정·삭제 면제·원복·플래그 소모 시점 (LLM 호출 없음)
├── smoke-foreign-change.sh      # 범위 밖 변경 원복 금지·범위 가드 회귀 (mock claude)
├── smoke-feature-worktree.sh    # 피처 전용 worktree 부트스트랩·finalize 회귀 — dirty snapshot·격리·재실행 재사용·거부 조건·3-way 반영·충돌·archive·정리
├── smoke-reapprove.sh           # DONE 이후 재승인(--reapprove) 회귀 — 지문 유효·범위 안/밖 변경·finalize 기록·REQUEST_CHANGES·거부 시 run-state 불변·보고서 reapprovals (mock)
├── smoke-implementation-units.sh # 구현 단위 직렬 실행 회귀 — 순서·겹침 없음·중단/재개·lock·unit scope·unit 사이 리뷰어 0회·targeted test·rolling context (mock)
├── smoke-worker-regression.sh  # worker-regression 하네스 회귀 — 가짜 워커로 DONE=exit 0 / DOC_GAP=exit 2 + 체크포인트가 production 이 인정하는 impl PASS 위에 생김 · provenance 가드 불변 · usage summary v3 (LLM 호출 없음)
├── smoke-fast-check.sh          # 프로젝트 빠른 검사 연결 회귀 — fixture 프로젝트의 정상·위반·실행 오류 명령: 미설정 생략·리뷰어 0회·수정→재검사→리뷰→TEST→LINT·한도·타임아웃·읽기 전용 위반·worktree 실행·승인 오용 방지 (mock)
├── smoke-verification-gates.sh  # 검증 게이트 회귀 — Unit 정적 검사(PASS·위반·오류·읽기 전용·수정 턴 1회·설정 변경)·위험도별 추가 검증(LOW·HIGH·UNKNOWN·위반→재승인)·DONE 사후 분석 보고서 (mock)
├── smoke-check-plan.sh          # 검사 계획 사전 전달·검사 진단 요약 회귀 — 미설정 무변화·Unit/빠른 검사 사전 안내·안내 문서 경로 검증·큰 로그 요약(8 KiB)·판정은 종료 코드·세션 연속성 (mock)
├── smoke-codex-app-server.sh    # Codex App Server backend 회귀 — 가짜 App Server 프로세스(fake-codex-app-server.mjs)로 프로토콜·재개 안전성·역할 정책·사용량, codex exec 0회 (mock)
├── smoke-codex-app-server-pipeline.sh # Codex App Server(검증자·워커·리뷰어) + native 수정자 혼합 종단 — 실제 feature-run.sh 로 DONE 까지 (mock)
├── fake-codex-app-server.mjs    # 위 두 스모크가 CODEX_BIN 으로 쓰는 가짜 codex — app-server stdio JSONL, 시나리오별 실패 주입 (테스트 전용 Node.js 프로세스)
├── smoke-node-free.sh           # node 없는 PATH 에서 계약 명령·러너 G0·--contract-draft/--contract-impact·codex-app-server.sh run/reconcile/hooks 를 native·legacy·app_server 설정으로 (mock)
├── fake-codex-app-server.py     # 위 스모크의 가짜 codex(Python) — 사례에 필요한 메서드만
├── smoke-runtime-upgrade.sh     # JS 런타임 시절의 피처·호출 기록을 Rust 런타임으로 재개 — 체크포인트 재사용·상태별 재개 규칙·업그레이드 전 native 요청은 NATIVE_STALE_REQUEST (mock)
├── smoke-runtime-artifact.sh    # 런타임 실행 파일 검증(manifest·SHA-256·대상·runtime-info)·러너 G0 의 RUNTIME_ARTIFACT_INVALID
├── smoke-contract-parity.sh     # 고정된 기준 JS(reference-js/, 운영 경로 밖) 대 Rust feature-contract 차등 시험
├── smoke-app-server-parity.sh   # 고정된 기준 JS 대 Rust feature-codex-app-server 차등 시험(같은 가짜 서버 시나리오)
├── smoke-cli-exit-mismatch.sh   # CLI 종료코드 ≠ 의미적 완료 회귀 — 워커 유효 결과/불확실 변경(WORKER_OUTCOME_UNCERTAIN)/디자이너·수정자 변경 후 non-zero 는 다음 검증자·리뷰어로, 안전 게이트 우선, read-only 결과 재사용 (mock)
├── validator-cases.md           # 검증자 판정 감도 회귀 세트 설명
├── validator-cases/             # 고정 픽스처 39개 (문서·src·expected.json)
├── validator-regression.sh      # 실제 검증자 모델로 회귀 실행 (프롬프트·스키마 변경 시)
├── reviewer-cases.md            # 리뷰어 판정 감도 회귀 세트 설명
├── reviewer-cases/              # 고정 픽스처 29개 (문서·base/·changed/·expected.json, Round 2 는 fixed/·prev-review.json)
├── reviewer-regression.sh       # 실제 리뷰어 모델로 회귀 실행 (리뷰어 프롬프트·스키마 변경 시)
├── worker-cases.md              # 워커 material-contract 충실도 회귀 세트 설명
├── worker-cases/                # 고정 픽스처 8개 (base/ 컴파일 가능한 Java + run-tests.sh, .agent-work/ 합의 문서·scope·unit 1개, expected.json, assert.py) + lib/javacheck.py
├── worker-regression.sh         # 실제 WORKER_MODEL 로 production run_worker 1회 → deterministic assertion (검증자·리뷰어·수정자 미호출, LLM 판정 없음)
├── regression-pool.sh           # 세 유료 회귀의 공용 사례 실행기(source 전용) — -j N(기본 1·최대 4), 병렬이면 첫 사례 선행 확인, 결과 파일 집계, 중단 시 자식까지 종료
└── solution-shape-cases.md      # REQUIRED/DELEGATED 판정 사례 — material decision 과 local implementation expression 의 경계

.codex/
├── hooks.json                   # codex PreToolUse 훅 등록 (프로젝트 레벨)
└── hooks/worker_guard.sh        # 워커 가드: commit/push·index 조작·삭제·프로젝트 밖 이동 차단, 검사 못 한 호출은 불허 (프로젝트별 보호를 추가하면 지문을 CODEX_APP_GUARD_REVIEWED_SHA256 에 등록)

feature-live                     # 실시간 로그 뷰어 (러너가 자동으로 연다 — tail -f 대체, 수동 실행은 절대 경로)
conventions.md                   # 선택: 모든 역할에 추가 주입할 프로젝트 규범
```

프롬프트(페르소나)·판정 스키마·흐름 제어가 분리되어 있어 문구 수정은 `prompts/*.md`,
판정 필드 변경은 `schemas/*.json`, 루프 정책은 `scripts/*.sh`만 건드리면 된다.

## 요구사항

- [Claude Code](https://claude.com/claude-code) CLI (`claude`): 로그인 상태
- OpenAI Codex CLI (`codex`): 로그인 상태. 기본 backend(`CODEX_BACKEND=app_server`)는 이 바이너리의 `codex app-server` 를 쓴다(`codex-app-server.sh preflight` 가 설치된 버전의 프로토콜 지원을 모델 호출 없이 확인한다)
- 설치할 때만: Rust toolchain(rustup·cargo — 버전은 `rust/rust-toolchain.toml` 이 고정). `install.sh` 가 소스의 `rust/` 를 `cargo build --locked --release` 로 한 번 빌드해 두 실행 파일(`feature-contract`·`feature-codex-app-server`)과 `runtime-manifest.json` 을 `.claude/skills/feature/bin/` 에 두고, 활성 파일을 바꾸기 전에 manifest·SHA-256·대상 OS/arch·`--runtime-info` 를 검증한다. 빌드된 런타임이 있으면 `./install.sh --runtime-dir <dir> <대상>` 으로 빌드만 건너뛴다(검증은 같다). 빌드·검증이 실패하면 기존 설치·`config.sh`·진행 중 산출물은 그대로다.
- 파이프라인 실행에는 Rust·Cargo·Node.js·npm·네트워크가 필요 없다(native·legacy·app_server 모두). 실행 파일은 설치 루트 기준 절대 경로로 부르고 PATH 에서 찾지 않는다. 실행 파일이 없거나 바뀌었으면 러너·App Server 사전 검사가 모델 호출 전에 `RUNTIME_ARTIFACT_INVALID` 로 멈춘다 — `install.sh` 를 다시 실행한다. 무결성 검사는 manifest 대조와 실행 호환성 확인이며 서명 수준의 보호가 아니다.
- 플랫폼: 빌드와 스모크는 macOS arm64(aarch64-apple-darwin)에서만 실행했다. macOS x86_64·Linux x86_64/aarch64(WSL 포함)·Windows Git Bash 는 실행하지 않아 미검증이다. 다른 OS/arch 용으로 빌드된 실행 파일은 검증에서 거부된다(`target`).
- 이전 설치의 `config.sh` 에 남은 `CODEX_APP_SERVER_NODE_BIN` 은 읽지 않는다(실행을 막지도 node 를 돌리지도 않는다). `install.sh` 가 한 번 안내하며, 그 줄은 지워도 된다.
- `jq`, `uuidgen`, `envsubst`(gettext). macOS: `brew install jq gettext`
- git 저장소 (브랜치 생성·diff 리뷰·훅 판정에 사용)

## 설치

1. 이 저장소의 `.claude/` 와 `.codex/` 를 대상 저장소 루트에 복사한다.
   이미 `.claude/settings.json` 이 있으면 hooks 항목을 병합한다.
   기존 설치를 갱신할 때 `.claude/hooks/inject_conventions.sh` 가 구버전(매 UserPromptSubmit 마다 `conventions.md` 전체 주입)이면
   `install.sh` 가 `[WARN]` 과 함께 `inject_conventions.sh.new` 를 둔다. 새 훅은 interactive 오케스트레이터 세션당 첫 프롬프트에만 주입하고
   (`session_id` 별 마커, `$TMPDIR/claude-conventions-injected/`), 파이프라인 child Claude(`FEATURE_ROLE_CHILD=1`)에는 주입하지 않는다.
   child 는 `run_readonly_json_role`/`run_edit_role` 이 conventions 를 이미 명시 전달하므로 훅까지 넣으면 turn 마다 중복 cache read 가 생긴다.
   커스터마이즈가 없으면 `.new` 로 덮어쓰면 된다.
   `install.sh` 는 `SKILL.md`·`prompts/`·`schemas/`·`scripts/`(런타임 모듈 `scripts/lib/` 포함)·`references/` 를 한 단위로 스테이징한 뒤 교체한다. `SKILL.md` 가 가리키는
   `references/*.md` 가 소스에 하나라도 없거나 비어 있으면 아무것도 교체하지 않고 실패한다(성공 메시지 없음). `references/` 가 없던 구버전 설치는
   업데이트 때 새로 배포되며 `config.sh`·`core_rules.md`·훅 스크립트 보존 정책은 그대로다. 설치 뒤 참조 문서가 사라지면 러너가 exit 1 로 시작을 거부한다.
   **압축 복구 훅**: `.claude/hooks/compact_recovery.sh` 를 `SessionStart` 의 `"matcher": "compact"` 로 등록한다(기본 `settings.json` 에 포함). 기존
   `settings.json` 은 덮어쓰지 않으므로, 미등록이면 `install.sh` 가 `[WARN]` 과 추가할 항목을 출력한다 — 등록하지 않으면 압축 뒤 복구 지침이 주입되지 않는다.
   이 훅은 `inject_conventions.sh` 의 세션당 1회 정책을 바꾸지 않고, 압축 직후 1회만 "SKILL.md 와 현재 단계의 참조 문서를 디스크에서 다시 읽으라" 는
   지침을 넣는다. conventions 는 **본문을 싣지 않고 경로만** 알려 준다 — 훅 출력이 10,000자를 넘으면 전체 대신 파일 경로와 앞부분 미리보기만 전달되므로
   긴 conventions 가 조용히 잘리지 않게 크기와 무관하게 다시 읽게 한다. 피처 worktree(`feature/*`)가 없으면 프로젝트 루트 파일 경로를, 있으면 worktree 사본
   경로(최대 20개)를 알려 준다(어느 피처가 진행 중인지는 훅이 고르지 않는다). `install.sh` 는 이 훅이 `SessionStart` 에 있어도 `matcher` 가 `compact` 가
   아니면 미등록으로 본다. 별도 `CLAUDE.md`/`AGENTS.md` 는 필요 없다.
   압축된 세션(`session_id`)이 러너 시작 기록(`parent-sessions.jsonl`)·native 요청의 dispatch/소유 세션·이어가기 기록으로 피처에 결속돼 있으면, 이 훅은 위 일반 지침 대신
   `scripts/feature-recovery.sh` 의 짧은 projection 을 낸다: 피처 id·worktree·run-state·pending native 요청·이어가기(살아 있는 감시자 여부)·다음 허용 행동·마지막
   `[SKILL REFERENCE]` 줄·결정 원장·conventions 경로. PREPARED 는 dispatch 한 번, 살아 있는 감시자가 있으면 재실행·재dispatch 없이 대기, 감시자 없는 RESULT_READY 는
   같은 러너 명령 한 번이다. 다만 사용자 취소(이번 감시 세대의 `.cancel`·`STOPPED/CANCELLED`)·부모 세션 종료(`OWNER_SESSION_GONE`)·다른 세션 소유 요청은
   이보다 먼저 판정해 dispatch·재실행 없이 사용자에게 보고하고 묻게 한다(재실행은 새 감시 세대를 열어 취소를 푼다). 결속 피처가 여럿이면 모두 나열하고 사용자에게 확인하게 한다(임의로 고르지 않는다). projection 은 기록을 쓰지 않고 승인·합의·체크포인트를
   만들지 않는다 — 압축 요약은 사용자 승인이 아니며, 판정은 러너 게이트가 한다. 계약 원문·테스트 로그·역할 결과는 싣지 않는다.
   **PreCompact 훅**: `.claude/skills/feature/scripts/hooks/precompact.sh` 를 `PreCompact`(matcher 없음)로 등록한다(기본 `settings.json` 에 포함, 미등록이면
   `install.sh` 가 `[WARN]` 과 항목을 출력). 결속 피처의 상태 줄을 압축 요약에 글자 그대로 남기라는 지침만 내고(10,000자 미만) 압축을 막지 않는다. PostCompact 는
   결정 제어가 없어 쓰지 않는다 — 압축은 전사의 `compact_boundary` 로 관측한다. 실제 Claude Code 의 훅 전달 시점·요약 반영은 스모크(fixture)로 증명되지 않으므로
   설치 버전에서 `/compact` 뒤 첫 응답의 주입 문맥으로 확인한다.
2. `.claude/skills/feature/config.sh` 의 `CHANGE_ME` 를 채운다.
   ```bash
   DESIGN_REVISION_MODEL="<설계 수정 모델>"   # 검증자 BLOCK 뒤 합의 문서를 고치는 하위 실행(DESIGNER 역할). 오케스트레이터 세션의 모델은 여기서 제어하지 않는다
   DESIGNER_EFFORT="<지원 effort>"
   VALIDATOR_MODEL="<검증자 모델>"
   VALIDATOR_EFFORT="<지원 effort>"       # 게이트 모드 기본 medium — 검증자는 구현을 막을 최소 사유만 판정
   VALIDATOR_PROFILE="guided"             # 판정 전략 오버레이. 빈 값이면 VALIDATOR_MODEL 의 정확한 ID 로 기본값(매핑에 없는 모델은 conservative)
   WORKER_MODEL="<워커 모델>"
   WORKER_EFFORT="<지원 effort>"
   REVIEWER_MODEL="<리뷰어 모델>"
   REVIEWER_EFFORT="<지원 effort>"
   FIXER_MODEL="<수정자 모델>"
   FIXER_EFFORT="<지원 effort>"
   TEST_CMD="<프로젝트 테스트 명령>"    # 예: "npm test", "./gradlew test", "venv/bin/pytest tests -q"
   LINT_CMD="<프로젝트 린트/빌드 검증 명령>"   # 복잡도·중복·dead code 분석기도 여기에 구성(eslint/sonar, radon, detekt, knip, jscpd…)
   FAST_CHECK_CMD=""                      # (선택) 리뷰 전 프로젝트 빠른 검사 명령. 빈 값 = 미설정(생략) — 아래 "프로젝트 빠른 검사"
   UNIT_CHECK_CMD=""                      # (선택) unit 마다 targeted test 앞에서 도는 정적 검사 명령 — 아래 "검증 게이트"
   RISK_VERIFY_CMD=""                     # (선택) 리뷰 승인 뒤 TEST_CMD 앞에서 도는 위험도별 추가 검증 명령 — 아래 "검증 게이트"
   CHECK_GUIDE_FILE=""                    # (선택) 프로젝트가 쓴 검사 규칙 안내 문서의 worktree 상대 경로 — 아래 "검사 계획 사전 전달"
   ```
   `CLAUDE_BACKEND="native"` 면 `install.sh` 가 이 값으로 `.claude/agents/feature-<역할>.md` 를 이미 만들어 둔다(`[OK] native Agent 정의 준비`). 모델·effort 를 바꿨으면
   이 프로젝트에서 Claude Code 세션을 열기 전에 `bash .claude/skills/feature/scripts/native-agent-bridge.sh prepare-agents` 로 정의를 다시 맞춘다. 이미 열려 있는 세션은 재시작한다.
   이 순서를 건너뛰면 러너가 첫 모델 호출 전에 `NATIVE_AGENT_RESTART_REQUIRED` 로 멈추고 재시작을 요구한다.
   `config.sh` 는 사용자 설정 전용이다 — 런타임(헬퍼·계약/포맷 버전 상수·경로 초기화·설정 가드)은 `scripts/lib/` 에 있고 `scripts/lib/bootstrap.sh` 가 이 파일을 읽는다.
   그래서 런타임·버전 상수만 바뀐 업데이트는 `config.sh` 병합이 필요 없다. 기존 `config.sh` 는 보존되고, 소스 템플릿과 다르면 `config.sh.new` 가 새 선택 설정의 설명·기본값 참고용으로 놓인다(`[INFO]`, 수동 단계 아님).
   모델별 지원 effort가 다르므로 모델과 effort를 함께 맞춘다. 실제 허용 여부는 각 CLI가 검증한다.
   빈 값이나 `CHANGE_ME`가 남으면 config.sh 가드가 스크립트 실행을 거부한다(예외: 프로젝트 명령을 실행하지 않는 조회 전용 `codex-app-server.sh status|preflight|hooks` 는 `TEST_CMD`/`LINT_CMD` 의 `CHANGE_ME` 를 넘어간다).
   **기존 설치의 backend**: `install.sh` 는 기존 `config.sh` 를 덮어쓰지 않는다. `CLAUDE_BACKEND`·`CODEX_BACKEND` 줄이 없는 설정은 기본값 `native`·`app_server` 로 돈다(설치가 `[INFO]` 로 알린다).
   `claude -p`·`codex exec` 로 시작한 진행 중 피처는 자동으로 옮겨 가지 않고 `SESSION_CLI_MISMATCH`/`SESSION_BACKEND_MISMATCH` 로 멈춘다 — 그 피처를 마치려면 `legacy_cli`/`legacy_exec` 를 명시한다.
   App Server 를 쓰기 전에 `bash .claude/skills/feature/scripts/codex-app-server.sh preflight` 로 codex 호환성과 설치된 런타임 실행 파일을 확인한다. 런타임 분리 이전의 `config.sh`(런타임 코드·버전 상수가 든 것) 위에는 새 스크립트가 설치되지 않는다 — 아래 "구 설치 이관".
3. (선택) 프로젝트별 보호가 필요하면 훅을 추가한다. 생성 코드·마이그레이션 편집 금지 같은 규칙은
   `.codex/hooks/worker_guard.sh` 와 claude `PreToolUse` 훅에 같은 패턴(경로 grep → exit 2)으로 넣는다.
4. (선택) 저장소 루트에 `conventions.md`를 두면 모든 역할에 주입된다. 파일이 없으면 생략한다. `core_rules.md`는 워커에게만 별도로 주입된다.
5. `.gitignore` 에 `.agent-work/` 를 추가한다.

### 구 설치 이관 (런타임 분리 이전 `config.sh`)

런타임이 `scripts/lib/` 로 분리되기 전의 설치는 `config.sh` 안에 헬퍼 본문과 버전 상수를 갖고 있다. `install.sh` 는 대상 `config.sh` 를 먼저 판정한다
(소스 저장소의 `scripts/lib/config-layout.sh` — 대상 런타임은 로드하지 않는다). 아래 둘 중 하나라도 있으면 분리 이전 설정이다.

- 런타임 함수 이름의 정의 줄(`name() …` / `function name …`) — 이름은 `scripts/lib/` 모듈이 정의하는 함수 전부다(`render_prompt`·`role_backend` 등, 분리 이전의 모든 `config.sh` 가 정의한다)
- 런타임 소유 이름의 대입: `FEATURE_RUNTIME_CONTRACT_VERSION`·`VALIDATOR_CONTRACT_VERSION`·`REVIEWER_CONTRACT_VERSION`·`REVIEW_CHECKER_VERSION`·`CONSENSUS_CHECKPOINT_VERSION`·`REVIEW_CHECKPOINT_VERSION`·`PROJECT_ROOT`·`FEATURE_SKILL_DIR`(`export` 형태 포함)

주석·설정 대입·`source ~/.secrets` 같은 줄, 런타임 이름이 아닌 사용자 함수, 여러 줄 설정 문자열 안의 함수 모양 줄(예: `TEST_CMD` 안의 `run_checks() {`)은 판정하지 않는다.
판정은 줄 단위다(Bash 파서가 아니다) — 여러 줄 문자열이라도 줄 첫머리가 위 이름의 정의·대입이면(예: `PROJECT_ROOT=… ./run-tests` 로 시작하는 줄) 위반으로 보고 그 줄을 보여 준다. `env PROJECT_ROOT=…` 처럼 쓰거나 스크립트 파일로 옮긴다.
로더는 `config.sh` 를 읽은 결과도 본다 — 문법 오류·`return N`·마지막 명령의 실패로 0 이 아닌 값이 나오면 로드가 멈춘다(`[ -f F ] && source F` 로 끝내지 말고 `if [ -f F ]; then source F; fi`).
`set -e` 없이 로드하면 로더의 `[FAIL]` + exit 1 이고, `set -e` 호출자(러너·루프)는 그 자리에서 셸이 원래 종료 코드로 끝난다(예: `return 7` → exit 7, 로더의 `[FAIL]` 없음). 분리 이전 설정이면 `install.sh` 는 **활성 코드를 하나도 바꾸지 않고** exit 1 로 멈춘다.
`config.sh` 는 그대로 두고 이관용 `config.sh.new`(설정 전용 템플릿)와 안내(위반 줄 목록 포함)를 출력한다. 자동 병합은 하지 않는다. 절차:

1. 진행 중인 피처를 먼저 마치거나 수리한다(아래 호환성 제한). 실행 중인 러너가 있으면 설치하지 않는다.
2. 백업: `cp .claude/skills/feature/config.sh .claude/skills/feature/config.sh.pre-runtime-split`
3. 이관(둘 중 하나):
   - (i) `config.sh.new` 를 새 `config.sh` 로 삼고 기존 사용자 값(모델·effort·CLI·backend·명령·한도·경로·알림·환경 변수 표현식)을 그대로 옮긴다.
   - (ii) 기존 `config.sh` 에서 위반 줄을 지운다 — `# 헬퍼` 구분선 이하 전부, 검증자·리뷰어 계약 버전·체크포인트 포맷 버전 블록, `PROJECT_ROOT`·`FEATURE_SKILL_DIR` 두 줄.
4. **backend 줄이 없던 설정**: `config.sh.new` 는 소스 템플릿 그대로(`native`·`app_server`)다. 기존 `config.sh` 에 backend 줄이 없어도 기본값 `native`·`app_server` 로 돈다.
   `claude -p`·`codex exec` 로 진행 중인 피처를 마쳐야 하면 `CLAUDE_BACKEND="legacy_cli"`·`CODEX_BACKEND="legacy_exec"` 를 직접 명시한다.
5. `install.sh` 를 다시 실행한다. 판정을 통과할 때까지 활성 코드는 바뀌지 않는다.

**호환성 제한.** 지문 계산식·입력·버전 값은 바뀌지 않으므로 기존 완료 피처·합의 PASS·완료 unit·리뷰 승인 기록은 그대로 유효하다. 예외는 하나다.

- 구 런타임이 발행하고 아직 수용되지 않은 native 요청(`.agent-work/native-agent/pending.json`)은 브리지 파일의 해시가 바뀌어 새 런타임의 수용 단계에서 `NATIVE_STALE_REQUEST` 로 거부된다(자동 재발행·discard 없음).
  업데이트 전에 같은 명령을 재실행해 수용까지 끝내거나, 사용자 결정으로 기존 `redispatch`/`discard` 절차를 밟는다.
  `install.sh` 는 대상 저장소의 모든 worktree 에서 미수용 `pending.json` 이나 살아 있는 러너 락(`.runner.lock/pid`)을 찾으면 활성 코드를 바꾸기 전에 `[FAIL]` 로 멈춘다.
  거부를 감수하고 설치하려면 `./install.sh --allow-inflight <대상>` 으로 실행한다(경고만 낸다).
- 완료 불명 Codex App Server turn 은 종전 정책대로 막힌다. 업데이트 전에 `bash .claude/skills/feature/scripts/codex-app-server.sh status` 로 확인·수리한다.
- 이 검사는 설치 시작 시점의 사전 검사일 뿐 락이 아니다. 검사 직후 시작한 러너는 막지 못하므로 설치하는 동안에는 러너를 시작하지 않는다.
  WORK_DIR 평가나 worktree 목록 조회가 실패하면 `--allow-inflight` 와 무관하게 설치를 멈춘다.

## 사용

Claude Code 세션(오케스트레이터 — 이 세션의 모델은 `config.sh` 로 제어되지 않는다)에서 "feature" 또는 "피처"를 명시하며 기능 구현을 요청하면
스킬이 발동한다. 사소한 수정·단일 파일 변경에는 쓰지 않는다.

```
피처: 주문 취소 API 추가하고 재고 원복까지 처리해줘
```

피처는 처음부터 전용 git worktree 에서 돈다. 러너를 `--feature <id>` 로 실행하면 branch `feature/<id>` 와 worktree `../<repo>-feature-<id>` 를 id 로 결정론적으로 정하고 없으면 원본 working tree 의 현재 상태를 bootstrap 커밋 없이 snapshot tree 로 옮겨 만든다. 이 상태에는 미커밋 tracked 변경·untracked 가 포함되고 gitignore 파일·`.agent-work` 는 빠진다. 원본 branch/HEAD/index/working tree 는 그대로이고 snapshot 도중 원본이 바뀌면 실패한다. 같은 id 로 다시 실행하면 그 worktree 와 `.agent-work` 를 이어서 쓴다. 서로 다른 피처는 동시에 실행할 수 있고 서로에게도 원본에도 보이지 않는다. 완료 후 merge·commit·worktree 삭제는 자동으로 하지 않는다. `DONE` 뒤 오케스트레이터가 사용자에게 묻는다. 사용자가 승인했을 때만 `--finalize` 로 결과를 원본 working tree 에 **커밋 없이** 반영하고 worktree·피처 브랜치를 정리한다. 수동 `--worktree <dir> --branch <name>` 도 그대로 쓸 수 있다.

```bash
bash .claude/skills/feature/scripts/feature-run.sh --feature 018               # → ../<repo>-feature-018, branch feature/018
bash .claude/skills/feature/scripts/feature-run.sh --feature 018 --finalize    # DONE 뒤, 사용자 승인 뒤에만. 원본 working tree 에서 실행
bash .claude/skills/feature/scripts/feature-run.sh --feature 018 --reapprove   # DONE 뒤 worktree 를 고쳐 finalize 가 승인 지문으로 거부될 때만. 사용자 승인 뒤에만(유료 리뷰어 호출) — 재리뷰·verify 뒤 다시 DONE
bash .claude/skills/feature/scripts/feature-run.sh --feature 018 --contract-impact   # 미리 보기(모델 0회·run-state/체크포인트 불변·부트스트랩/게이트 복사 없음 — 파생물 .unit-contract/·live.log 만 쓴다): 지금 문서 상태로 재실행하면 다시 도는 합의·unit 과 고치면 안 되는 참조 절. DONE 이면 '잠재적 영향'으로 구분해 보고
```

finalize 는 `HEAD` 대비 diff 를 붙이지 않는다. worktree 생성 시 원본의 dirty 상태까지 snapshot 했으므로 B = 생성 당시 tree(`feature.json.bootstrap_tree`), O = 지금 원본, F = 지금 worktree 로 둔다. `merge(B, O, F)` 를 `git merge-tree` 로 object 상에서만 계산한 뒤, 임시 index 로 원본 working tree 에만 materialize 한다. 원본 index(staged 상태)·branch·HEAD 는 그대로이고 commit·stash 도 없다. 반영 전에 `<원본>/.agent-work/archive/worktree/<id>/<timestamp>/`(manifest.json, feature.patch(B→F, binary 포함), finalize.json, agent-work/) 를 남긴다. 반영 결과를 다시 snapshot 해 기대 merge tree 와 같을 때만 `git worktree remove` + `git branch -D` 를 한다. 같은 hunk 충돌은 자동 해결하지 않고 `FINALIZE_CONFLICT`(exit 2) 로 전부 보존한 채 멈춘다. 병합 결과 M 이 검사한 F 와 다르면(원본의 다른 미커밋 변경과 합쳐짐) archive 전에 M 을 임시 detached worktree 에 풀어(피처 worktree 의 gitignore 의존성은 symlink) 정상 verify 명령으로 모델 없이 검사한다. 실패면 `FINALIZE_MERGE_FAILED`, 검사를 못 돌렸으면 `FINALIZE_MERGE_UNVERIFIED`(exit 2, 아무것도 쓰지 않음)이고, 후자는 사용자가 `--finalize --accept-merge <M>` 으로 정했을 때만 반영한다. 증거는 `finalize.json.merge_verification` 에 남는다. 반영은 `APPLYING` 기록 뒤에 하고, 그 기록이 남은 채 다시 실행하면 원본을 기록의 O·M 과 경로 단위로 대조해 반영 완료(기록만 잇기)·미반영(새로)·일부 반영(남은 경로만)·외부 변경(`APPLY_INCOMPLETE`, 되돌리지 않음)으로 나눈다. 정리만 실패하면 `APPLIED_CLEANUP_INCOMPLETE` 로 기록하고 재실행 시 정리만 재시도한다. 성공한 피처에 같은 명령을 다시 내리면 `already finalized` 로 끝난다(worktree 재생성·delta 재적용 없음). 커밋은 finalize 와 별개로 사용자가 따로 요청할 때만 하며, 그때는 `finalize.json.source_after_tree` 와 지금 원본 tree 가 같아야 한다(`feature_finalized_source_current <id>`).

피처 변경분을 페이지로 보려면 원본 working tree 의 Claude Code 세션에서 `/feature-patch <id>` 를 부른다. `scripts/feature-patch.sh` 가 finalize 뒤에는 마지막 archive 의 `feature.patch`, finalize 전에는 피처 worktree 의 지금 상태(B→F)로 `.agent-work/feature-patch/<id>/`(index.html·patch.txt·meta.json)를 만들고, 스킬이 그 두 파일을 비공개 claude.ai Artifact 로 올린다(파일 목록·증감 막대·파일별 diff·복사). 다시 부르면 같은 URL 에 새 버전으로 올린다.

진행 상황 관찰은 러너가 시작할 때 `feature-live` 창을 자동으로 연다(같은 worktree 에 이미 열려 있으면 lock 으로 감지해 다시 열지 않는다). 수동으로 열려면 별도 터미널에서 절대 경로로 실행한다(피처 worktree 에 `feature-live` 가 없으면 원본 저장소 루트의 파일을 worktree 로 `cd` 한 뒤 실행):

```bash
"$(git rev-parse --show-toplevel)/feature-live"
```

파이프라인 시작 전에 켜도 `live.log` 생성을 기다렸다가 자동으로 스트리밍을 시작한다.

### 프로젝트 빠른 검사 (선택)

프로젝트가 빠른 컨벤션 검사 명령을 갖고 있으면 LLM 구현 리뷰어를 부르기 전에 그 명령을 먼저 돌려, 명백한 위반에 리뷰 호출을 쓰지 않게 할 수 있다. 스킬은 명령을 연결하고 결과를 구분할 뿐이다 — 어떤 도구로 무엇을 검사할지는 프로젝트가 정한다(특정 언어·도구·규칙 파일 형식을 요구하지 않는다). 전체 계약은 `references/pipeline-contracts.md` 의 "프로젝트 빠른 검사".

**설정** — `.claude/skills/feature/config.sh` 의 사용자 설정 영역. 설정하지 않으면(빈 값이거나 줄이 없는 기존 config.sh) 종전 흐름 그대로이고 로그에 `[fast-check] 생략(…): FAST_CHECK_CMD 미설정` 만 남는다.

```bash
FAST_CHECK_CMD="scripts/convention-check.sh"   # 피처 worktree 루트에서 bash -c 로 실행된다
FAST_CHECK_TIMEOUT_SEC=120                      # 제한 시간(초). 넘으면 실행 오류
```

**명령 계약**

| 항목 | 내용 |
|---|---|
| 실행 위치 | 피처 worktree 루트(원본 저장소가 아니다). 검사 스크립트는 저장소에 커밋돼 있어야 worktree 에 존재한다 |
| 종료 코드 | `0` 정상 / `1` 규칙 위반 / 그 외·타임아웃 = 실행 오류 |
| 진단 | 위반이면 규칙·파일·위치·내용을 stdout/stderr 로(형식 자유 — 워커가 원본을 그대로 읽는다). exit 1 인데 출력이 없으면 실행 오류 |
| 읽기 전용 | 자동 수정·포매팅·파일 생성/삭제·`git add` 금지. 실행 전후 작업 트리와 git index 를 비교해 달라졌으면 실행 오류(변경은 원복하지 않고 보존) |
| 환경 변수 | `FAST_CHECK_ROOT`(worktree 루트), `FAST_CHECK_CHANGED_FILES`(이번 피처가 바꾼 파일 목록 파일 — 변경 파일만 검사할 때. 경로는 인용 없는 실제 문자열, 한글 포함 그대로) |
| 타임아웃 | 명령은 자기 프로세스 그룹에서 돌고, 제한을 넘기면 그룹 전체를 TERM → KILL 로 정리한 뒤 실행 오류로 처리한다 |

기존 도구의 종료 코드가 이 계약과 다르면 프로젝트에 얇은 어댑터 스크립트를 둔다. 예(도구가 위반을 2, 내부 오류를 다른 값으로 알리는 경우):

```bash
#!/usr/bin/env bash
# scripts/convention-check.sh — 변경 파일만 검사하고 종료 코드를 0/1/그 외로 옮긴다
files="$(grep -E '\.(ts|tsx)$' "$FAST_CHECK_CHANGED_FILES" || true)"
[ -n "$files" ] || exit 0                      # 검사 대상 없음 = 정상
printf '%s\n' "$files" | xargs my-linter --no-fix   # 자동 수정 옵션은 끈다(읽기 전용)
case $? in 0) exit 0;; 2) exit 1;; *) exit 3;; esac
```

**실행 시점** — 리뷰어를 부르기 직전마다 한 번: 모든 구현 단위가 끝난 뒤 첫 리뷰 전, 수정자(Fixer) 뒤 다음 리뷰 전, 다른 수정 경로(verify 실패의 워커 수정·review-gap 워커)에서 리뷰로 돌아올 때, 재개 시, 그리고 기존 승인을 재사용하기 전. unit 마다 돌지 않으며 unit 의 targeted test 와 최종 `TEST_CMD`/`LINT_CMD` 는 그대로다. 과거 통과 기록으로 검사를 건너뛰지 않는다(성공 캐시 없음).

**결과와 복구**

- 통과 → 리뷰어 호출.
- 규칙 위반 → 리뷰어를 부르지 않고, Feature Worker 세션의 수정 턴 1회(진단 로그 전달) → 재검사 → 통과한 코드만 리뷰. 한도는 `MAX_TEST_RETRIES`(피처 누적, verify 재시도와 따로). 소진되면 `NEED_USER(FAST_CHECK_RETRIES_EXHAUSTED)` — 진단(`.agent-work/fast-check/check-NNNN.log`)을 보고 직접 고치거나 검사 쪽을 고친 뒤 같은 명령으로 재실행하면 검사부터 다시 돈다.
- 실행 오류(도구 누락·타임아웃·계약 밖 종료 코드·읽기 전용 위반) → 자동 수정 없이 `NEED_USER(FAST_CHECK_ERROR)`. 원인을 고치고 같은 명령으로 재실행.
- 워커 수정이 범위 밖을 건드리면 `SCOPE_VIOLATION`, 규칙이 합의 문서·conventions 와 충돌하거나 모호하면 `UNDECIDED`(사용자 결정) — 기존 경로 그대로다.
- 수정 턴이 도중에 끊겼거나(러너 강제 종료) 범위 위반으로 멈춘 뒤 그대로 재실행하면, 검사·모델 호출 전에 그 턴부터 판정한다 — 범위 밖 변경이 남아 있으면 다시 `SCOPE_VIOLATION`, 완료를 확인할 수 없는데 코드가 바뀌었으면 `WORKER_OUTCOME_UNCERTAIN`(호출 전 tree 로 되돌린 뒤 재실행), 미결정이 기록되기 전에 끊겼으면 그 질문을 다시 기록해 `UNDECIDED`. 끝난 수정 턴은 재실행으로 다시 확정돼도 한도를 한 번만 쓴다.
- 실패 상태에서는 승인이 생기지 않으므로 verify·DONE·finalize 로 넘어갈 수 없다. 체크포인트나 `run-state.json` 을 지우거나 고쳐서 넘기지 않는다.

진행 중인 피처가 있을 때 검사를 새로 켜거나 끄지 않는다(워커 세션 계약에 포함되어 다음 워커 호출이 `WORKER_SESSION_MISMATCH` 로 멈춘다). 실제 규칙 선정과 프로젝트 쪽 검사 스크립트 작성은 프로젝트의 몫이다.

### 검증 게이트 — Unit 정적 검사 · 위험도별 추가 검증 · DONE 사후 분석 (선택)

결정론적으로 잡을 수 있는 문제를 LLM 호출 전에 막고, 통과 여부를 모델의 주장이 아니라 실제 실행 결과로 증명하기 위한 선택 기능이다. 셋 다 새 에이전트·리뷰어·수정 루프·재시도 한도를 추가하지 않고, 설정하지 않으면 종전 흐름 그대로다. 전체 계약은 `references/pipeline-contracts.md` 의 "Unit 정적 검사 · 위험도별 추가 검증"·"DONE 뒤 사후 분석 보고서".

```
Worker(unit) → [UNIT_CHECK_CMD] → targeted test → … 모든 unit → [FAST_CHECK_CMD] → Reviewer → [RISK_VERIFY_CMD] → TEST_CMD/LINT_CMD → DONE → post-run-report.json
```

**설정** — `config.sh` 사용자 설정 영역(둘 다 기본 빈 값 = 미설정, 줄이 없는 기존 config.sh 도 미설정으로 동작).

```bash
UNIT_CHECK_CMD="scripts/unit-check.sh"     # 빠르고 국소적인 규칙만. UNIT_CHECK_TIMEOUT_SEC=120
RISK_VERIFY_CMD="scripts/risk-verify.sh"   # 위험도 판정 + 그 위험도의 추가 검증. RISK_VERIFY_TIMEOUT_SEC=600
```

시작할 때 러너가 `[CHECKS] UNIT_CHECK=… FAST_CHECK=… RISK_VERIFY=… TEST=ENABLED LINT=ENABLED` 한 줄로 유효 설정을 보여 준다. 빠지면 안 되는 검사는 `REQUIRED_CHECKS="UNIT_CHECK FAST_CHECK"` 처럼 적어 두면, 그 명령이 비어 있을 때 모델 호출 0회로 `ENV_ERROR` 로 멈춘다(허용 값 `UNIT_CHECK FAST_CHECK RISK_VERIFY`, 빈 값·줄 없음 = 종전 그대로).

명령 계약은 프로젝트 빠른 검사와 같다(worktree 루트 실행, exit 0 정상 / 1 위반 + 진단 출력 / 그 외·타임아웃 실행 오류, 읽기 전용, 성공 캐시 없음). 검사 도구와 규칙은 프로젝트가 소유한다 — 스킬에는 언어·프레임워크 규칙이 없다.

**테스트 실행 한도** — unit targeted test 는 `TARGETED_TEST_TIMEOUT_SEC`(초, 기본 1800), 최종 verify 는 `VERIFY_TIMEOUT_SEC`(초, 기본 3600, TEST_CMD+LINT_CMD 합산) 안에서 자기 프로세스 그룹으로 돈다(환경 변수 우선, 양의 정수가 아니면 `ENV_ERROR`, 계약 지문 비포함). 한도를 넘기면 러너가 그룹을 끝내고 `TIMEOUT` 으로 본다. 테스트 명령의 종료 코드 계약: 124 = 하위 실행기의 시간 초과 → `UNIT_TEST_TIMEOUT`/`VERIFY_TIMEOUT`, 125 = 실행기가 결과를 확정하지 못함·129 이상 = 신호 종료 → `UNIT_TEST_INCONCLUSIVE`/`VERIFY_INCONCLUSIVE` — 모두 수정 턴 없이 `NEED_USER` 로 멈추고, 0 은 통과, 그 밖의 코드는 기존 수정 루프다. 이 저장소의 스모크 실행기 `tests/run-smokes.sh` 는 스모크마다 `SMOKE_TIMEOUT_SEC`(기본 1200) 한도를 두고 TIMEOUT(한도 초과·스모크 exit 124) 124 → 누락·결과 불명(스모크 exit 125·신호 종료)·설정 오류 125 → 실패 1 → 통과 0 으로 끝난다. 상세는 `references/pipeline-contracts.md` 의 "테스트 실행 한도".

**기준선 사전 검사(선택)** — `BASELINE_CHECK=1`(기본 0)이면 첫 유료 호출 전(워커가 코드를 바꾸기 전)에 지금 tree 에서 TEST_CMD→LINT_CMD 를 `VERIFY_TIMEOUT_SEC` 한도로 한 번 돌린다. 기준선에서 이미 실패(`BASELINE_CHECK_FAILED`)·검사 불가(`BASELINE_CHECK_INCONCLUSIVE`)·검사가 작업 트리를 바꿈(`BASELINE_CHECK_BYPRODUCT`, 되돌리지 않음)이면 모델 0회로 멈춘다. 결과는 tree 에 결속해 `.agent-work/baseline-check.json` 에 남고, 같은 tree 의 PASS 가 있으면 다시 돌리지 않는다. 피처마다 전체 테스트가 한 바퀴 더 도는 비용이 있다.

**무진행 감시** — 러너를 백그라운드로 띄울 때 `bash <skill_dir>/scripts/runner-watch.sh <피처 worktree> [--stall-sec 1200] [--also <경로>] [--startup-sec 60]` 를 함께 띄우면(러너보다 먼저 띄워도 된다 — 시작 대기 뒤 없으면 `START_TIMEOUT`) `.agent-work` 가 한도 넘게 안 바뀔 때 `[RUNNER-WATCH] STALL`(러너·자손 CPU·경과 시간 포함)을 한 번 알리고, 신호는 보내지 않는다(STALL 은 실패 확정이 아니다 — 중단은 사용자 결정 뒤 러너와 자손 전체를 TERM 하고 같은 명령으로 재실행).

**Unit 정적 검사** — unit 워커 턴 뒤 그 unit 이 바꾼 파일(`UNIT_CHECK_CHANGED_FILES`)을 대상으로 한 번 돈다. 위반은 targeted test 실패와 **같은 수정 턴 1회**로 함께 고친다(한도 `MAX_TEST_RETRIES` 공유 — 둘 다 실패해도 워커를 두 번 부르지 않는다). 실행 오류·읽기 전용 위반은 워커 없이 `UNIT_CHECK_ERROR`.

```bash
#!/usr/bin/env bash
# scripts/unit-check.sh (예: 변경 파일만 검사하는 어댑터) — 자동 수정 옵션을 쓰지 않는다
files=(); while IFS= read -r f; do case "$f" in *.ts|*.tsx) [ -f "$f" ] && files+=("$f");; esac; done < "$UNIT_CHECK_CHANGED_FILES"
[ "${#files[@]}" -gt 0 ] || exit 0
npx eslint --no-fix "${files[@]}"; rc=$?          # eslint: 0 정상 / 1 위반 / 2 실행 오류 — 계약과 같다
exit "$rc"
```

무엇을 어디에 둘지: Unit 검사 = 변경 파일의 formatter 검사·lint·국소 규칙 / 빠른 검사 = 전역 아키텍처 의존성·전체 범위 규칙 / 위험도 검증 = 기본 테스트가 다루지 않는 위험. 같은 비싼 검사를 두 곳에 걸지 않는다.

진행 중인 피처에서 `UNIT_CHECK_CMD` 를 켜거나 바꾸면: 이미 완료된 unit 은 워커 재호출 없이 새 명령으로 **검사만** 다시 돌고(통과하면 체크포인트 유지, 위반이면 `UNIT_CHECK_STALE_VIOLATION` 으로 사용자에게), 남은 unit 은 새 명령을 따른다. 워커 세션 전제는 바뀌지 않는다.

**위험도별 추가 검증** — 리뷰 승인 뒤 프로젝트 명령 하나가 변경(`RISK_VERIFY_CHANGED_FILES`)의 위험도를 정하고 필요한 검증을 직접 실행한 다음 결과 JSON 을 `$RISK_VERIFY_RESULT` 에 쓴다.

```bash
#!/usr/bin/env bash
# scripts/risk-verify.sh (예) — 경로 규칙은 프로젝트가 정한다
level=LOW; checks='[]'
if grep -qE '^src/(auth|payment)/' "$RISK_VERIFY_CHANGED_FILES"; then
  level=HIGH
  npm run test:authz-bypass || { echo "[authz-bypass] 권한 우회 테스트 실패"; exit 1; }   # 위반 = exit 1 + 진단
  checks='[{"name":"authz-bypass","status":"PASS"}]'
elif grep -qE '^db/migrations/' "$RISK_VERIFY_CHANGED_FILES"; then
  level=UNKNOWN                                    # 규칙으로 판정할 수 없으면 추측하지 않는다 → 사용자에게
fi
printf '{"risk_level":"%s","checks":%s}\n' "$level" "$checks" > "$RISK_VERIFY_RESULT"
```

| 결과 | 처리 |
|---|---|
| exit 0 + `risk_level` LOW·MEDIUM·HIGH·CRITICAL | 통과 → `TEST_CMD` |
| exit 1 + 진단 | 위반 → 기존 워커 수정 1회 → **리뷰 재승인** → 재검증(한도는 최종 테스트 수정과 공유). 남으면 `RISK_VERIFY_RETRIES_EXHAUSTED` |
| exit 0 인데 결과 JSON 없음·형식 오류, 그 외 종료 코드, 타임아웃, 소스·index 변경 | 실행 오류 → `RISK_VERIFY_ERROR`(위험도를 LOW 로 가정하지 않는다, 자동 수정 없음) |
| `risk_level` UNKNOWN 또는 `needs_human: true` | `RISK_VERIFY_NEEDS_USER` — 모델에게 추측시키지 않고 사용자에게 |

위험도가 높다는 이유만으로 LLM 을 더 부르지 않는다. 사람의 확인을 받는 방법(승인 기록 등)은 프로젝트의 검증 명령이 정한다.

**DONE 사후 분석** — DONE 직후 `.agent-work/post-run-report.json` 이 생긴다(모델 호출 0회, 기존 기록 집계).

- `cost_summary`: `usage-summary.json` 과 같은 숫자 + 워커 수정 턴·리뷰어 재호출·수정자 비용, 전체 모델 호출 수, 실행 시간. 보고 비용(reported)과 추정 비용(estimated)을 섞지 않고, 관측하지 못한 호출은 0 이 아니라 `cost_unknown_invocations` 다. 기계적 검증이 막은 횟수는 적지만 "절감액"은 계산하지 않는다(`counterfactual_savings.usd: null`).
- `verification_summary`: unit 단계와 feature 단계의 검증 결과를 나눠 적는다(미설정은 SKIPPED, 기록 없음은 미관측).
- `worker_sessions`(보고서 버전 2): 워커 세션 세대·unit 별 지표 — `usage_summary` 의 `by_worker_generation`·`by_unit` 값을 그대로 옮긴다(다시 계산하지 않는다). `generations` 는 세대 오름차순으로 `generation`·`invocations`·`api_requests`(num_turns 합)·`api_requests_unobserved_invocations`·`cache_read`·`cache_write`·`output`·`estimated_cost_usd`·`cost_unknown_invocations`·`usage_unobserved_invocations`·`context_peak_max`·`context_compactions`·`compaction_pre_tokens_max`, `units` 는 unit 순서로 같은 지표(세대 제외), `rotations` 는 `worker-session.json` 의 교체 기록(없으면 `[]`). 세대·unit 표식은 native 워커 행만 가지므로 이 기능 이전 기록·다른 backend 의 워커 행은 여기에 없다.
- `record_integrity`: 집계에 쓴 실행 기록(JSONL)에 읽을 수 없는 줄이 있으면 `complete:false` 와 파일별 줄 수를 적는다 — 그때의 집계는 읽힌 줄만 센 것이다(항목별 `corrupt_records`). 손상과 미관측은 구분된다. `usage.jsonl` 이 손상돼도 보고서는 만들어지고, 비용은 읽힌 줄만의 하한값으로 표시된다(`cost_summary.unreadable_usage_records`·`totals_are_lower_bound` — 읽지 못한 호출은 0 달러가 아니다).
- `failure_analysis`: 관측된 실패 유형·횟수·근거 경로. `root_cause` 는 직접 증거가 없으면 `UNKNOWN` 이다.
- `rule_candidates`: 같은 오류가 반복됐다는 근거가 기록에 있을 때만 만드는 개선 후보(`CODEBASE_CONSTRAINT`·`STATIC_CHECK`·`RUNTIME_TEST`·`LLM_REVIEW_REQUIRED`·`NEEDS_HUMAN_ANALYSIS`). 검사 진단 줄을 `[rule-id] 경로:줄: 내용` 형식으로 내면 같은 규칙의 반복을 식별한다. `auto_promote` 는 항상 `false` — DONE 뒤 코드·conventions·검사 규칙을 자동으로 고치지 않으며, 개선은 사용자가 골라 별도 작업으로 한다. Feature 간 반복 여부는 확인하지 않는다(`unverified`).

보고서 생성이 실패해도 DONE 은 그대로다(경고 + `post-run-report.error.log`). 이미 DONE 인 피처를 다시 실행하면 모델·검증 명령을 부르지 않고, 보고서가 없을 때만 다시 만든다.

**제한과 비용상 트레이드오프**

- Unit 검사·위험도 검증은 캐시하지 않는다: unit 검증 회차마다, verify 에 들어올 때마다 명령을 다시 실행한다(LLM 호출이 아니라 프로젝트 명령의 실행 시간이 든다). 느린 검사를 `UNIT_CHECK_CMD` 에 두면 unit 수만큼 반복된다.
- 완료 unit 의 검사 증거는 명령(`cmd_sha256`)·검사 대상 코드(`subject_fingerprint` — 그 unit 의 scope 안 내용)·정책 입력(`policy_fingerprint` — 어느 unit 의 scope 에도 없는 파일 + 명령이 가리키는 검사 스크립트 + `UNIT_CHECK_POLICY_PATHS` 로 선언한 경로)에 묶인다. 검사 뒤 그 코드가 바뀌거나(뒤 unit·수정자·worker-fix·수동 수정) 검사 스크립트·규칙이 바뀌면 review·verify 앞에서 **워커·리뷰어 호출 없이 그 unit 의 검사만** 다시 돈다(위반이면 `UNIT_CHECK_STALE_VIOLATION`). 수정자가 바꾼 경우도 다음 리뷰어 호출 전에 재검사한다(위반 코드에 리뷰어 호출을 쓰지 않는다). 다른 unit 의 scope 에만 속한 변경은 재검사를 일으키지 않는다 — 그래서 **이번 피처의 unit 이 직접 고치는 규칙·설정 파일**(어느 unit 의 scope 안에 있는 검사 정책)은 `config.sh` 의 `UNIT_CHECK_POLICY_PATHS="config/lint-rules.yml …"` 에 적어야 그 파일이 바뀔 때 완료 unit 을 다시 검사한다(적지 않으면 과거 PASS 가 재사용된다 — 하네스는 검사기가 무엇을 읽는지 모른다). 적은 경로가 작업 트리에 없으면(오타) 워커를 부르기 전에 `ENV_ERROR` 로 멈춘다 — 첫 unit 이 만들 파일(그 unit 의 scope 안)만 그 unit 의 검사 때까지 유예한다. gitignore 된 설정·전역 도구 버전처럼 작업 트리 밖의 입력과 다른 unit 의 코드를 함께 읽는 교차 파일 규칙도 지문에 없다 — 그 범위는 캐시 없는 빠른 검사·리뷰·최종 테스트가 맡는다.
- 검사·검증이 파일이나 git index 를 바꾸면(읽기 전용 위반) 그 변경이 실제로 되돌려질 때까지 재실행이 다시 멈춘다(Unit 검사: 바뀐 경로 + index / 위험도 검증·빠른 검사: index). 다른 파일을 더 고치거나 검사 명령만 고치는 것으로는 풀리지 않는다. 자동 원복은 없다.
- 위험도 검증의 결과 JSON 은 형식(`checks[].name`·`status` PASS/FAIL/SKIPPED, `reasons[]` 문자열)과 종료 코드의 일관성을 검사한다: `checks` 에 FAIL 이 있는데 exit 0 이면 통과가 아니라 `RISK_VERIFY_ERROR`(`RESULT_INCONSISTENT`)다.
- 위반 하나는 워커 수정 턴 하나를 쓴다(unit 한도·verify 한도 공유). 검사가 엄격할수록 리뷰어가 볼 위반은 줄지만 수정 턴과 `*_RETRIES_EXHAUSTED` 중단은 늘 수 있다.
- 위험도 판정의 정확도는 프로젝트 명령에 달려 있다. 스킬은 결과 JSON 의 형식과 UNKNOWN 처리만 강제한다.

### 검사 계획 사전 전달 · 검사 진단 요약

`UNIT_CHECK_CMD` 나 `FAST_CHECK_CMD` 를 설정했으면, 러너는 워커를 부르기 직전에 **설정값만으로** 작은 검사 계획(`.agent-work/units/<id>/check-plan.json`)을 만들어 워커 프롬프트에 경로와 짧은 요약을 싣는다. 워커는 코드를 쓰기 전에 어떤 결정론적 검사가 언제 도는지, 선언된 규칙·설정 파일이 어디 있는지 안다. 목적은 뻔한 위반 때문에 드는 수정 턴(unit test-fix · check-fix)을 줄이는 것이다.

- 검사 명령·모델을 추가로 부르지 않는다. 실제 검사는 종전 위치(Unit 검사 = unit 워커 턴 뒤, 빠른 검사 = 모든 unit 뒤 리뷰 직전)에서 그대로 다시 돌고 종료 코드로 판정한다. 계획은 사전 안내일 뿐이다.
- 명령 문자열에서 규칙을 추측하지 않는다. 규칙 경로는 `UNIT_CHECK_POLICY_PATHS` 와 명령 문자열에 나온 작업 트리 파일만 싣고, 없으면 `unknown` 으로 적는다. 규칙을 사람이 읽을 문서로 정리해 두었으면 `CHECK_GUIDE_FILE="docs/check-guide.md"` 처럼 worktree 상대 경로를 적는다 — 본문은 프롬프트에 붙지 않고 경로만 간다. 틀린 경로는 워커 호출 전에 멈춘다.
- 두 검사와 안내 문서가 모두 미설정이면 계획 파일도 프롬프트 블록도 없다.
- 검사가 위반·오류로 끝나면 원본 로그 옆에 8 KiB 이하의 요약(`check-NNNN.log.digest.json` — 후보 줄·마지막 줄·잘림 여부·원본 경로)이 생긴다. 수정 턴은 요약을 먼저 보고 필요할 때만 원본을 읽는다. 원본 로그·실행 기록·판정은 그대로다.
- 워커 프롬프트 템플릿(`worker-unit.md`)이 바뀌었으므로, 이 버전으로 올리기 전에 워커 단계에 들어간 **진행 중인 피처**는 `WORKER_SESSION_MISMATCH` 로 멈춘다(워커 세션 계약 지문). 이전 버전에서 마치거나 `--new` 로 시작한다. 처리되지 않은 native 요청은 `NATIVE_STALE_REQUEST` 가 된다. native 요청을 발행한 뒤 검사 명령·제한 시간·안내 문서 내용이나 워커가 고칠 수 없는 선언 정책 파일이 바뀌어도 같다(워커가 자기 scope 안의 규칙 파일을 고친 것은 해당하지 않는다).
- 토큰·비용 절감 폭은 실모델로 재지 않았다. mock 실측: 2 unit 피처에서 unit 워커 첫 턴 프롬프트는 계획 블록만큼(약 1.2 KB) 늘고, 10,001 줄(369 KB) 검사 로그의 수정 턴 진단 묶음은 약 4 KB 다.

상세 계약: `references/pipeline-contracts.md` 의 "검사 계획 사전 전달 · 검사 진단 요약".

### ntfy 완료 푸시 알림 (선택)

`DONE`(리뷰 승인 + 테스트·린트 통과 — 사용자 승인 뒤의 `FINALIZED` 가 아니다)이 기록되면 러너가 [ntfy](https://ntfy.sh) HTTP API 로 휴대폰 푸시 알림을 보낸다(`scripts/notify-done.sh`). 발송 경로는 `curl` HTTP 요청 하나뿐이고 `uname`/OS 조건문이 없어 macOS·Linux·Windows(Git Bash/WSL) 어디서든 같게 동작한다.

1. 휴대폰에 ntfy 앱(iOS/Android)을 설치하고 고유한 토픽을 구독한다. public 서버(ntfy.sh)에서는 토픽 이름이 곧 접근 권한이므로 추측 불가능한 이름을 쓴다.
2. 러너를 실행하는 쉘 환경에 환경변수를 설정한다(저장소·config.sh 에 개인 토픽·토큰을 하드코딩하지 않는다):

```bash
export NTFY_TOPIC="feature-done-x7k2q9"   # 필수 — 비어 있으면 발송을 생략하고 로그만 남긴다
export NTFY_URL="https://ntfy.sh"         # 선택 — self-host 서버면 교체 (기본값 https://ntfy.sh)
export NTFY_TOKEN="tk_..."                # 선택 — 보호 토픽 인증. argv 가 아니라 curl --config(stdin)으로 전달돼 ps·로그에 남지 않는다
export NTFY_TIMEOUT=5                     # 선택 — HTTP 전체 타임아웃(초, 기본 5)
```

알림 본문에는 프로젝트명·feature id·완료 상태(`DONE`)·완료 시각·finalize 승인 대기 여부가 들어간다. 알림은 부수 효과다: 미설정·HTTP 실패 어느 쪽도 `DONE` 결과(exit 0)·상태 전이·종료 코드를 바꾸지 않는다. 발송은 피처당 1회다 — 이미 `DONE` 인 피처를 재실행하면 재발송하지 않고(`notify-done.sent` 마커 + 조기 종료), `--new` 로 새 피처를 시작하면 마커도 아카이브돼 다시 발송된다. topic·token 은 `live.log` 에 기록하지 않는다.

라운드 한도는 `config.sh`에서 조정한다:

```bash
MAX_SPEC_ROUNDS=2    # 문서 합의 라운드 (design/impl 각각 적용)
MAX_IMPL_ROUNDS=1    # 구현 리뷰-수정 라운드 (리뷰 2회 + 수정 1회. 첫 수정으로 안 풀리면 남은 이슈를 사용자에게)
MAX_TEST_RETRIES=1   # 최종 테스트 실패 시 워커 재수정 허용 횟수
```

## 산출물 (`.agent-work/`, gitignore 대상)

| 파일 | 내용 |
|---|---|
| `request.txt` | 사용자 요구 원문(최초 1회 뒤 불변) |
| `contract-draft.toon` (+ `.base`) | 오케스트레이터의 계약 초안(TOON) — 러너가 시작 때 수용 |
| `feature-contract.json` / `contract-state.json` | 계약 정본(canonical JSON) / 정본·원장 무결성 checkpoint(러너 전용) |
| `implementation-units.json` / `.lock.json` | 구현 단위 manifest(기능 단위, 배열 순서 = 실행 순서) / 워커 진입 시 확정한 불변 사본 |
| `units/<id>/` | unit 별 체크포인트: `unit.json`·`scope.json`·`before.tree`·`worker-before/after.tree`·`worker-result.json`·`targeted-test-NN.log`·`done.json`(version 2: `spec_hash` + `unit_contract_fingerprint`) · `done-tree.json`(완료 시점 tree — `done.json` 과 같은 `completed_at` 으로 묶임, native 경계 재평가의 이관 기준) · `contract/`(유효 계약 스냅샷: `baseline/`·`first/`·`history/`·`contract.json`) · `worker-contract.json`(마지막 워커 턴이 받은 계약 지문) · `changed-contract.diff`(재개 턴에 준 실제 diff) |
| `unit-contract-impact.json` | 사용자가 쓰는 영향 확정 `{version:2, target_fingerprint, affected_units, unaffected_units}` — `target_fingerprint` 는 판단 당시 확정 대상 계약의 지문이고 적용 직전에 현재 값과 다시 대조한다. 러너가 적용 후 `unit-contract-impact.used.<시각>.json` 으로 옮긴다 |
| `unit-contract-impact.request.json` | 러너가 쓰는 확정 요청: 현재 `target_fingerprint` 와 대상 unit 별 상태·local/전역 계약 지문(적용되면 `.request.used.<시각>.json`) |
| `units/<id>/unit-check/` · `risk-verify/` | Unit 정적 검사 · 위험도별 추가 검증 실행 기록(설정했을 때만, 형식은 `fast-check/` 와 같고 `unit_id` / `risk_level`·`checks`·`needs_human` 이 붙는다). 수정 턴에 넘긴 진단 묶음: `units/<id>/unit-verify-NN.diag.log`, `risk-verify/check-NNNN.diag.log` |
| `units/<id>/targeted-test.history.jsonl` · `reviews/verify.history.jsonl` | targeted test · 최종 테스트/린트 실행 기록(append-only 증거 — 재개 판정에 쓰지 않는다) |
| `post-run-report.json` | DONE 뒤 사후 분석(비용·검증·실패 회고·규칙 개선 후보 — 모델 호출 0회). 생성 실패 진단은 `post-run-report.error.log` |
| `fast-check/` | 프로젝트 빠른 검사 실행 기록(설정했을 때만): `check-NNNN.log`(명령 출력 원본)·`check-NNNN.changed-files.txt`·`last.json`/`history.jsonl`(status PASS/VIOLATION/ERROR·kind·cmd·cwd·exit_code·duration_sec·tree 전후·modified_paths). 워커 수정 턴 결과는 `check-fix-NN-result.json` |
| `reviews/invalid-review.json` | 리뷰어 출력 계약 위반 기록(`REVIEW_OUTPUT_INVALID`): attempt/round·원본 경로·결과 SHA256·invocation id·리뷰 입력 지문(작업 트리·범위·직전 리뷰·conventions + 계약 문서 request/design/implementation/approach/decisions 내용 해시)·검사기 버전·위반 배열. 재검증으로 수용될 때는 세션 확정과 체크포인트 전환이 끝난 뒤에만 `REVALIDATED` 로 닫힌다 |
| `run-state.json` / `worker-result.json` | 러너 상태(재개 힌트) / 워커 결과 JSON(`DONE`/`UNDECIDED`, `undecided`, `delegated_choices`, `tests` — 모든 unit 완료 후 unit 결과를 합친 것) |
| `worker-baseline.tree` | 워커 진입 직전 작업 트리의 git tree SHA. 리뷰 diff 와 `new_file_roots` 소유권 판정의 시점 기준선(변경 소유권 증거가 아니며 원복 근거로 쓰지 않는다) |
| `decisions.jsonl` | append-only 원장 — USER_DECISION(오케스트레이터) + DISPOSITION(러너가 붙인 디자이너·수정자 처분) |
| `user-escalation-resume-<target>.json` | design/impl 합의 에스컬레이션의 사용자 수리 체크포인트: 사유·마지막 리뷰(경로+해시)·blocker 사본·발생 시점 지문·답 줄·수리 지문, `WAITING_USER` → `USER_RESOLVED`(검증자 PASS 아님) / `SUPERSEDED` |
| `reviews/` | 라운드별 판정 JSON (`validator-design-*`, `validator-impl-*`, `impl-attempt-*/reviewer-*`) |
| `state.json` / `usage.jsonl` / `live.log` | 단계 상태 / invocation 별 usage telemetry / 실시간 로그 |
| `cli-anomalies.jsonl` / `worker-outcome.guard.json` / `designer-scope.guard.json` | CLI 종료코드 불일치 복구 기록(append-only: role·cli·label·raw_exit_code·recovery=STRUCTURED_RESULT\|FORWARD_TO_VALIDATOR\|FORWARD_TO_REVIEWER·evidence; `usage.jsonl` 의 raw exit_code/success 는 그대로) / 결과 없는 불확실 워커 변경의 fail-closed 가드(호출 전 tree) / 디자이너의 문서 밖 source 변경 가드(호출 전 tree). codex read-only 결과는 invocation 전용 임시 `-o`(`<out>.invocation-<id>.tmp`)에만 쓰이고 usable 할 때만 `<out>` 으로 옮겨진다 |
| `notify-done.sent` | ntfy 완료 알림 발송 마커(피처당 1회) — 있으면 `done` 재진입에도 재발송하지 않는다. `--new` 가 archive 로 옮겨 새 피처는 다시 발송된다 |
| `archive/` | 이전 피처 산출물 보관 (새 피처 시작 시 자동 이동) |
| `feature.json` | (피처 worktree) 부트스트랩 기록 — version 2: branch·worktree·source_root·head·`snapshot_tree`·`bootstrap_tree`(finalize 기준선 B)·mode·created_at |
| `archive/worktree/<id>/<timestamp>/` | (원본) finalize 기록 — `manifest.json`·`feature.patch`(B→F)·`finalize.json`(status·B/O/F/merge tree·`source_after_tree`·cleanup·충돌 목록)·`agent-work/`(worktree 산출물 사본) |

### usage telemetry (`usage.jsonl`)

`usage.jsonl` 한 행 = CLI invocation 한 번의 관측 telemetry. 세션 누계가 아니며, 같은 Claude 세션을 `--resume`해도 행은 invocation 별로 기록한다.
writer 는 append-only 원시 기록만 하고 session 별 delta·누적 total·가격 추정을 하지 않는다. 집계는 그 위에서 한다(`usage_summary` 또는 아래 jq).
세션은 key 로 관리하고 CLI 와 독립이다 — stage/attempt 단위(`designer-design`/`designer-impl`, `reviewer-a01`, `fixer-a01`)와 Feature 단위(워커 — `feature-worker` 세션 하나를 unit 턴으로 이어 쓴다, `worker-session.json` 저널). 합의 루프의 검증자만 호출마다 fresh 세션이다(`validator-<target>-round-NN-<invocation id>`).
같은 key 안의 라운드·재시도만 잇고(claude `--resume` / codex 는 원장 `.session-<key>.codex.json` 의 thread id 로 App Server `thread/resume`, legacy_exec 는 `exec resume <thread_id>`) 다른 stage/attempt 로는 대화 문맥을 넘기지 않는다(상태는 문서·JSON·체크포인트·지문으로만).
codex thread id 는 그 호출이 만든 thread 에서만 얻으며(App Server: `thread/start` 응답 / legacy_exec: 최초 실행 이벤트 JSONL 의 `thread.started`), resume 실패·원장 불일치·수용 미확인(App Server: 호출 기록 `.session-<key>.codex-turn.json` 의 상태 / legacy_exec: `.resume-pending.json` marker)은 새 세션으로 조용히 대체하지 않고 중단한다.
App Server 호출이 연 thread 는 호출이 끝날 때 보관(`thread/archive`)해 Codex 스레드 목록에 쌓이지 않게 하고, 재개 전에 원장의 thread id 로 되살린다(`thread/unarchive` — 판정·원장 불변, 불명 호출은 보관하지 않음. 상세는 `references/codex-app-server.md`).
Codex App Server 행(`source: codex-app-server`, `backend: codex_app_server`)은 `thread/tokenUsage/updated` 의 thread 누적값에서 그 호출의 turn 이벤트만 골라 `마지막 누적 − 기준 누적`(새 thread 는 0, 재개는 직전 호출 기록의 누적값)으로 낸다. 기준·이벤트가 없거나 손상되면 토큰·비용은 `null`(unknown)이다 — `codex exec` 이벤트 파서에 넣지 않는다.

```json
{"invocation_id":"…","label":"impl-review-a01-round-01","role":"REVIEWER","cli":"claude","model":"claude-sonnet-5","session":"…",
 "cost_usd":1.2914188,"input_uncached":38,"cache_read":2509959,"cache_write":158503,"output":14701,"input_effective":2668500,
 "tokens_total":null,"num_turns":12,"duration_ms":123456,"duration_api_ms":110000,"exit_code":0,"success":true,"source":"claude-result","recorded_at":"…"}
```

- `input_uncached` 는 cache read/write 를 제외한 입력. `input_effective` = `input_uncached + cache_read + cache_write`. 진단 편의용 파생값이며 provider billing 공식 필드는 아니다.
- `context_last_turn` — 그 invocation 의 마지막 model 호출이 실제로 넣은 입력 = 그 시점의 컨텍스트 창 점유량. claude 는 워커 호출을 `--output-format stream-json` 으로 받아(원본 `<raw>.stream.jsonl` 보존, `result` 이벤트가 **정확히 하나**일 때만 기존 단일 JSON 으로 추출 — 0개/복수/파싱 실패는 `CLAUDE_RESULT_MISSING|MULTIPLE|INVALID` 로 결과를 만들지 않고 `WORKER_OUTCOME_UNCERTAIN` 가드 경로로 간다) 마지막 `assistant` 메시지 usage 의 입력 합, codex 는 이 invocation 의 `thread.started.thread_id` 와 파일명이 일치하는 rollout(`~/.codex/sessions/**/rollout-*-<thread_id>.jsonl`, 정확히 1개일 때만 — 최근 파일을 집지 않는다) 마지막 `token_count.last_token_usage.input_tokens`(관측 전용 — 완료 판정에는 쓰지 않는다). `context_window` 는 모델 창 크기. 세션 교체 판단은 이 값을 먼저 쓴다.
- `input_per_turn` = floor(`input_effective` / `num_turns`) — 턴당 평균 입력, `context_last_turn` 이 `null` 일 때의 근사 대체값(`num_turns` 없으면 `null`).
- `cache_read` 는 현재 context 크기가 아니라 해당 invocation 안의 model turn 들에서 읽힌 cache 토큰 누계일 수 있으므로 `num_turns` 와 함께 해석한다.
- `null` 은 0 이 아니라 "관측 불가" 다. codex 는 `codex exec --json` 이벤트 JSONL 의 `turn.completed.usage` 를 invocation 안에서 합산해 `input_uncached`/`cache_read`/`cache_write`/`output`/`reasoning_output`/`num_turns`/`tokens_total` 을 채운다(`source: codex-events`). 비용은 provenance 로 나뉜다. `cost_usd` 는 provider 가 보고한 실제 비용(claude, codex 는 항상 null)이다. `estimated_cost_usd` 는 codex 토큰 × 명시적 가격표(`codex_model_pricing` — OpenAI API Standard 2026-10-30 조회, USD/1M, 입력/캐시 입력/30분 캐시 쓰기/12시간 캐시 쓰기/출력: `gpt-6.2-astra` 8/0.4/10/20/40(장문 16/0.8/20/40/60, 2026-11-18 조회), `gpt-6-astra` 10/1/12.5/25/50(장문 20/2/25/50/75), `gpt-5.6-sol` 4/0.4/5/10/20(장문 8/0.8/10/20/30, 2026-11-30 까지 유지 예정 프로모션 단가 — 2026-11-24 확인), `gpt-6-sol` 2/0.2/2.5/5/10(장문 4/0.4/5/10/15), `gpt-5.6-luna` 0.2/0.02/0.25/0.5/1.2(장문 ×2, 출력 1.8), `gpt-6-luna` 0.1/0.01/0.125/0.25/0.5(장문 ×2, 출력 0.75); 장문 = 요청 입력 > 272,000 이면 요청 전체; 정확한 ID 만 매칭, 가격표에 없는 모델은 null/`cost_kind: unknown`)의 **API 표준 요금 기준 환산 추정치**이며 실제 청구액이 아니다. 수식(schema_version 4)은 turn 마다 `(uncached × input + cache_read × cached + cache_write(30m) × 30분 단가 + cache_write(12h, 분리 관측 시) × 12시간 단가 + output × output) / 1M`(uncached 는 0 이상으로 clamp 하고 캐시 쓰기 토큰을 일반 입력으로 다시 과금하지 않음, reasoning 은 output 의 부분집합이라 중복 가산 없음)이고, 단가는 표준 구간이다. 장문 기준은 요청 단위인데 요청 단위 입력은 관측되지 않는다 — turn(App Server 는 호출 delta) 입력이 기준 이하면 그 안의 요청도 모두 기준 이하라 표준 단가가 확정이고, 기준을 넘는 turn 은 장문 단가로 확정하지 않고 표준 단가 값을 **하한**으로 내며 그 turn 수를 `long_context_undetermined_turns` 에 적는다(`long_context_turns` 는 `null`, invocation 누적으로는 판정하지 않음). 관측할 수 없는 과금 조건(캐시 쓰기 TTL → 30분 가정, service tier/리전 → standard 가정, 기준 초과 turn → `long_context_tier=undetermined` 하한)은 행의 `pricing_assumptions` 에 적힌다. 실제로 시작한 모든 child invocation 은 행 1개를 남긴다 — 결과 판정 실패(result 0개/복수/파싱 실패)·usage 이벤트 없음(`USAGE_EVENTS_MISSING`)·이벤트 JSONL 에 JSON 아닌 줄 혼재(`USAGE_EVENTS_CORRUPT`, 정상 turn 이 섞여 있어도 합산하지 않음)·`turn.completed.usage` 필수 필드 누락(`USAGE_FIELDS_INCOMPLETE`, `usage:{}` 는 0 이 아님)은 비용·토큰 `null` 의 `unknown` 행(`usage_observation_status`·`usage_error`·`raw_log`)으로 남고 0 달러로 숨지 않는다. `usage_summary` 는 `reported_cost_usd`(= `cost_usd`)·`estimated_cost_usd`·`combined_cost_usd_estimate`(둘의 합, 청구액 아님)·`cost_unknown_invocations`·`usage_unobserved_invocations`·`pricing_bases`·`pricing_assumptions`(중복 없는 목록)·`failed_invocations`(`success=false`)·`long_context_undetermined_invocations`(하한 추정 호출 수)를 따로 내고 `by_cli`/`by_model` 도 준다. 러너는 DONE 뿐 아니라 NEED_USER/NEED_DOCS/ENV_ERROR 로 멈출 때도, 예기치 않은 종료(EXIT trap, 1회)에도 같은 숫자로 비용 한 줄(자식 호출 건수·메인 오케스트레이터 미관측·중복 묶음 행 수·실패 건수 포함)을 `live.log` 에 남기고 `usage-summary.json` 을 쓴다(usage.jsonl 이 없으면 빈 상태로 표시).
- CLI 가 실패해도 파싱 가능한 usage 가 있으면 `exit_code`/`success` 와 함께 기록한다. 같은 `label` 이 재시도되면 행이 여러 개이며 `invocation_id` 로 구분한다.
- 옛 행(`in`/`out`)은 rewrite 하지 않는다. `usage_summary` 는 두 형식을 함께 읽는다.
- `usage_summary [usage.jsonl]` 은 전체와 `by_role`/`by_label`/`by_session` 그룹마다 `invocations`·`cost_usd`·`cache_read`·`num_turns`·`output`·`cache_read_per_turn`(cache_read 합 ÷ num_turns 합, num_turns 를 보고한 행만; 없으면 `null`)을 낸다. 어느 역할·호출·세션이 cache read 를 만드는지 보는 관측값이며 임계치·자동 세션 교체 같은 판단은 하지 않는다.
- 같은 `invocation_id` 의 행(소비 기록 전 중단 뒤 재실행 등)은 하나로 묶어 관측이 가장 완전한 행(같으면 나중 행)만 세고, 묶여 빠진 행 수를 `duplicate_usage_rows` 로 낸다(`invocation_id` 없는 옛 행은 각각 따로). 사후 보고서도 같은 묶음을 쓴다.
- `num_turns` 의 뜻은 backend 마다 다르다(claude -p 보고 turn / codex exec `turn.completed` 수 / App Server 호출당 1 / native API 요청 수). 묶음의 행이 한 backend 일 때만 `num_turns`·`cache_read_per_turn` 이 값이고 섞이면 `null` 이며, backend 별 뜻·합·호출 수는 `num_turns_by_backend` 에, 묶음의 backend 목록은 `backends` 에 있다.
- 요약의 `scope` 는 `child_invocations` 다 — 합계는 러너가 띄운 자식 호출뿐이고 피처 전체 비용이 아니다. `main_orchestrator` 는 부모 원장에 이 피처의 행이 없으면 `unobserved` 그대로다(아래).
- **부모 오케스트레이터(대화형 메인 세션) 사용량** — `.agent-work/parent-usage.jsonl`(usage.jsonl 과 분리된 append-only 원장, 행 = 부모 API 요청 하나). 러너가 락을 잡을 때 `CLAUDE_CODE_SESSION_ID` 를 `parent-sessions.jsonl` 에 적고, native dispatch·이어가기 기록의 세션과 함께 그 세션 전사를 **읽기 전용**으로 읽는다(프록시·추가 모델 호출 없음). 요청마다 자기 증거(dispatch tool_use_id·`--feature <id>`·worktree 경로·봉투 헤더)로만 피처에 귀속하고 여러 피처면 `shared`, 없으면 `unattributed`(피처 창 안에서만 보고)로 둔다. 비용은 Claude 가격표 기준 **API 표준 요금 환산 추정치**(구독 청구액 아님)이고 근거가 없으면 `unknown`(0 달러 아님)이다. 메시지 본문·도구 입출력은 저장하지 않는다.
  - 조회(모델·락·쓰기 없음): `bash .claude/skills/feature/scripts/feature-run.sh --feature <id> --cost-report [--json]`
  - 수집·분석·비교: `bash .claude/skills/feature/scripts/parent-usage.sh collect <worktree>` / `analyze [--worktree <dir>]... <transcript.jsonl>...`(offline — 예상 효과, 쓰기 없음) / `compare <a.json> <b.json>`(post-run-report = measured, analyze = expected, 값 없음 = unobserved). DONE 보고서는 만들기 전에 collect 를 돈다.
  - 실모델 비교는 같은 모델·effort·정책·계약·작업 snapshot·검사 환경에서 사용자 승인 뒤에만 한다 — 이 도구는 절감률을 계산하지 않는다. 한계: 압축 호출 자체의 비용·Claude Code 가 전사에 남기지 않는 전달(UserPromptSubmit 출력 등)은 미관측이다.
- **비용 예산(선택)** — config.sh 의 `FEATURE_MAX_COST_USD`·`FEATURE_WARN_COST_USD`·`ROLE_MAX_COST_USD`·`ROLE_WARN_COST_USD`(역할은 `WORKER=10 REVIEWER=3` 같은 쌍)·`COST_BUDGET_UNOBSERVED_POLICY`(`warn` 기본 / `stop`). 모두 비어 있으면 검사하지 않는다(종전 동작). 단위는 USD **API 표준 요금 환산 추정치**다: 피처 지출 = `usage.jsonl`(중복 묶음 뒤) reported + estimated + 부모 오케스트레이터 귀속 추정(검사 때 `parent-usage.jsonl` 을 collect). 공유·창 안 미귀속·추정 불가 행·미관측 세션·이번 관측이 불완전한 부모 세션(원장에 행이 있어도 이번 수집이 전사를 읽지 못했거나·원장 요청이 지금 전사에 없거나·중간 줄이 손상됨)은 옆에 따로 보이고 0 달러로 세지 않는다. 역할 지출은 그 역할의 자식 호출뿐이다.
  - 검사 지점은 러너가 통제하는 새 유료 호출 직전 네 곳(legacy CLI 호출·native 요청 발행·App Server 새 turn)과 native dispatch 직전의 PreToolUse 재검사(요청에 실린 예산으로)뿐이다. 넘으면 요청·turn 을 만들기 전에 `NEED_USER COST_BUDGET_EXCEEDED`(정책 `stop` 이고 모르는 비용이 있으면 `COST_BUDGET_UNOBSERVED`)로 멈추고, PreToolUse 는 거부만 하고 요청을 PREPARED 로 둔다(예산을 올리거나 지우고 재실행하면 러너가 그 요청의 예산 기록만 새 값으로 바꿔 다시 안내한다). 경고 수준은 `[WARN] COST_BUDGET` 줄만 남긴다. 형식이 틀린 값은 유료 호출 전 ENV_ERROR 다.
  - 막지 않는 것: 이미 도는 역할·준비된 결과의 소비·체크포인트·진단·검사(테스트·린트·`--contract-impact`·`--cost-report`)·finalize. 예산 때문에 모델·effort 를 바꾸거나 새 세션·재전송·원복을 하지 않고, 재개·`--new-review-attempt`·워커 세대 교체로 누적 지출이 초기화되지 않는다.
  - 한계: hard cap 이 아니라 통제 가능한 경계의 admission control 이다 — 진행 중인 자식 요청과 부모 세션 요청(러너 밖에서 과금)은 예산을 넘을 수 있다.
- 같은 묶음 지표에 `cache_write`(null 은 0)·`num_turns_unobserved_invocations`(num_turns 가 null 인 행 수)·`context_peak_max`(숫자 `context_peak` 의 최대)·`context_compactions`(숫자 `context_compactions` 의 합)·`compaction_pre_tokens_max` 가 있다 — 뒤 셋은 해당 값이 하나도 없으면 0 이 아니라 `null` 이다. 묶음 `by_unit`(키 = `unit_id`, 없으면 `"none"`)·`by_worker_generation`(키 = `worker_generation` 의 문자열, 없으면 `"none"`)이 더 있다.
- native Agent 행(`backend: claude_native`)의 컨텍스트 관측 필드: `context_peak`(그 호출 안 본 모델 호출 컨텍스트의 최대값 — `context_last_turn` 은 마지막 호출), `context_compacted`(자동 압축이 있었는가)·`context_compactions`(압축 횟수)·`compaction_pre_tokens`(압축 직전 토큰의 최대값), `context_window_source`(항상 `null` — native 런타임은 창 크기를 노출하지 않아 `context_window` 도 `null`). 비용 관측이 `partial` 이어도 이 값들은 따로 남는다. WORKER 행에만 `unit_id`(unit 밖 워커 호출은 `null`)·`worker_generation`(호출 시점 세션 세대)이 있다.

**변경 전후 비용 측정.** `usage.jsonl` 은 러너가 부른 child invocation(디자이너·검증자·워커·리뷰어·수정자)의 telemetry 만 담는다. interactive 오케스트레이터 세션 자체의 turn·cache read 는 여기에 없다. 그래서 두 층을 따로 비교한다.

- 상위 오케스트레이터: CodeBurn 에서 같은 피처 A/B 실행의 turns·calls·cache read·비용을 본다(conventions 훅 변경의 효과는 이 층에만 나타난다).
- 하위 역할(child): 같은 피처를 돌린 두 `usage.jsonl` 에 아래를 적용해 대조한다(세션 분리·child 중복 주입 제거의 효과는 이 층에 나타난다).

성공 기준을 `cache_read` 단독 감소에 두지 않는다. 세션을 stage/attempt 로 나누면 새 세션마다 저장소를 다시 읽으므로 `cache_write`·`input_uncached` 가 늘 수 있다. 동일 피처 A/B 실행의 총비용(CodeBurn 상위 + `cost_usd` 하위)·invocations/calls·num_turns·cache_read·cache_write·input_uncached 를 함께 놓고 총비용이 줄었는지로 판단한다.

```bash
bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh; usage_summary .agent-work/usage.jsonl' \
  | jq '{invocations, num_turns_by_backend, cache_read, cache_write, input_uncached, cost_usd, duplicate_usage_rows, sessions: (.by_session|length), by_role}'
```

```bash
jq -s '{cost_usd: (map(.cost_usd // 0) | add), input_uncached: (map(.input_uncached // 0) | add),
        cache_read: (map(.cache_read // 0) | add), cache_write: (map(.cache_write // 0) | add), output: (map(.output // 0) | add)}' .agent-work/usage.jsonl
```

### native 워커 세션 교체 상한의 비용 비교 실험(절차)

`WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS` 를 바꿔 가며 같은 피처를 돌려 비용·품질을 비교하는 절차다. 비교 스크립트는 없다 — 아래 위치의 값을 사람이 대조한다. 어느 값이 최적인지·얼마나 절감되는지는 이 절차의 결과로만 판단하고 미리 정하지 않는다.

- 실험군: Baseline = 기존 정책, A = `200000`, B = `300000`, C = `400000`, D = `600000`, E = `800000`.
  - Baseline(기존 정책)은 이 기능 이전의 스킬 코드(커밋 `16b8912`)로 실행한다 — unit 의 마지막 워커 호출 한 행의 `context_last_turn` 만 고정 임계치(1,000,000)와 비교하는 판정이다. 그 코드의 usage 행에는 `context_peak`·`unit_id`·`worker_generation` 이 없고 `post-run-report.json` 에 `worker_sessions` 절도 없으므로, Baseline 과는 `cost_summary`·`verification_summary`·리뷰 이슈만 비교한다.
  - `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0` 은 Baseline 이 아니다. 이 코드에서 절대 상한만 끈 판정(unit·세대·Agent 의 모든 호출 행의 `context_peak` 를 고정 임계치와 비교)이라, 앞선 호출의 초과·압축 전 증가가 이미 반영된다. 이 차이까지 나눠 보려면 별도 군(예: A0 = `0`)으로 둔다.
- 지정 방법: native 요청마다 러너가 다시 실행되므로, 환경 변수로 줄 때는 **매 실행 명령에** 붙인다(예: `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=300000 bash .claude/skills/feature/scripts/feature-run.sh`). 빠뜨린 실행은 기본값 400000 으로 판단한다. 실험군 동안 고정하려면 `config.sh` 의 같은 줄 값을 바꾼다.
- 같은 조건: 실험군 사이에 워커·리뷰어·수정자 모델과 effort, 기준 코드(같은 커밋에서 시작하는 새 worktree), 같은 합의 문서(구현 계약)와 implementation units 를 그대로 둔다. 실험군마다 새 피처 실행으로 시작한다.
- 비교 지표 위치: `post-run-report.json` 의 `cost_summary`(`by_role`·`fixer`·`reviewer`·`worker_fix_turns`), `worker_sessions`(세대별 호출·`context_peak_max`·압축 횟수·`rotations`), `verification_summary`(테스트 실패·수정 턴), `failure_analysis` 의 `REVIEW_ISSUE.by_category`(리뷰 이슈 category). 원자료는 `usage.jsonl`·`usage-summary.json` 이다.
- 판정 기준: Worker 비용만 줄고 Reviewer·Fixer 비용(또는 리뷰 이슈·수정 턴)이 늘면 절감으로 보지 않는다. 피처 전체(모든 역할) 추정 비용과 검증 결과를 함께 놓고 판단한다. 추정 비용은 API 표준 요금 환산이며 실제 청구액이 아니다.
- 유료 실행: 실험은 실제 모델을 부르므로 사용자가 승인한 뒤에만 실행한다.

### 부모 세션 조기 압축(선택)

interactive 오케스트레이터 세션을 기본보다 일찍 압축하는 설정 경로다. 스킬은 설정을 바꾸지 않는다 — 기본값은 그대로이고 어느 값이 최적인지 정하지 않는다.

- 후보: 현행 기본(설정 없음)·`100000`·`150000`·`200000`·`300000`. `config.sh` 의 `ORCHESTRATOR_AUTO_COMPACT_WINDOW` 에 비교할 후보 하나를 적어 둘 수 있다(비어 있으면 기본 동작, 적용하지 않고 기록·검사에만 쓴다).
- 조회: `bash .claude/skills/feature/scripts/compact-policy.sh status` — claude 버전, 이 명령을 띄운 프로세스의 `CLAUDE_CODE_AUTO_COMPACT_WINDOW`·`CLAUDE_AUTOCOMPACT_PCT_OVERRIDE`·`DISABLE_AUTO_COMPACT`·`DISABLE_COMPACT`(실행 중인 세션의 값이라는 증거가 아니다), 프로젝트 `.claude/settings.json`·`.claude/settings.local.json`·사용자 settings 의 `autoCompactWindow`·`autoCompactEnabled`·`env`.
- 검사: `bash .claude/skills/feature/scripts/compact-policy.sh plan [<tokens>|default] [--model <id>]` — 정수 ≥ 100000 이고, 모델 창을 아는 경우(`claude-opus-5-5`·`claude-sonnet-5-5`·`claude-fable-5-2` = 1,000,000) 그 창 이하만 수용한다. 창을 모르는 모델은 상한을 "미확인" 으로 표시한다. `--model` 이 없으면 `CLAUDE_CODE_SESSION_ID` 전사의 마지막 부모 요청 모델을 쓴다.
- 적용(사람이 직접, 공식 경로 중 하나): 프로젝트 `.claude/settings.local.json` 의 `{"env": {"CLAUDE_CODE_AUTO_COMPACT_WINDOW": "<tokens>"}}`, 또는 세션에서 `/autocompact <tokens>`(사용자 모델별 설정에 저장 — 전역 변경). 지금 셸에 export 해도 이미 떠 있는 세션에는 적용되지 않는다.
- 우선순위(문서화된 순서): `CLAUDE_CODE_AUTO_COMPACT_WINDOW` 환경 변수 > `/autocompact` > `--autocompact` > `autoCompactWindow`. settings 의 `env` 블록은 세션 시작 때 환경 변수가 된다.
- 범위·한계: window 는 하위 에이전트에도 적용된다(부모 전용 제어가 아니다). 설정한 window 는 실제 압축 시점이나 엄격한 토큰 상한이 아니다. 실행 중인 세션이 새 값을 쓰는지는 그 세션의 `/autocompact` 로 확인하고, 효과는 `parent-usage.sh` 보고의 압축 횟수·thrashing·압축 뒤 구간 비용으로 비교한다(실모델 비교는 사용자 승인 뒤).

### 러너 출력 표현(tool-output 훅)

러너는 매 종료의 마지막에 `[FEATURE-RESULT v1]` 블록(종료 코드·상태·사유·detail·`[SKILL REFERENCE]`/`[CONVENTIONS]` 줄·exit 42 의 dispatch·worktree·live.log 경로)을 낸다.
`.claude/skills/feature/scripts/hooks/tool-output.sh` 를 `PostToolUse`(`"matcher": "Bash"`, 기존 PostToolUse 항목 뒤)로 등록하면(기본 `settings.json` 에 포함, 미등록이면 `install.sh` 가 `[WARN]` 과 항목을 출력)
그 Bash 호출의 **모델이 보는 출력만** 짧게 바꾼다 — 명령 결과·파일·권한 승인·종료 상태·원장·native 결과 수용은 그대로다.

- 바꾸는 조건(전부): 도구가 Bash, 명령이 `feature-run.sh` 실행, foreground(`run_in_background`·`backgroundTaskId` 없음), 응답이 Bash 출력 모양(`stdout`·`stderr` 문자열, `interrupted`·`isImage` false), stdout 의 결과 블록이 정확히 하나, 실행 증거(블록이 `<worktree>/.agent-work/last-result.json` 을 `native-envelope.sh result` 로 그린 것과 같고, 그 파일의 `session_id` 가 훅 입력의 세션이며, 러너가 내용에 적은 `finished_at` 과 `run-state.json` 의 `updated_at` 이 모두 훅 입력 `duration_ms` 로 구한 호출 시간 안이고(`updated_at` 은 초 단위라 1초 여유), 그 러너 실행이 다른 호출에 먼저 묶이지 않았음 — 파일 mtime 은 보지 않는다. `duration_ms` 가 없거나, `false && …` 처럼 건너뛴 구간·옛 로그의 블록·고쳐 쓴 옛 파일은 해당 없음),
  출력을 낼 수 있는 파이프라인이 모두 러너 파이프라인(`cd`·`export` 같은 출력 없는 명령과 러너 파이프라인 안의 `| tail` 같은 필터만 허용 — `git status; 러너`·`러너 || echo …` 는 `MIXED_COMMAND`), 바꾼 표현이 원래 출력보다 작음(`NOT_SMALLER`),
  stdout·stderr 전체를 `<worktree>/.agent-work/tool-output/<tool_use_id>.txt` 에 저장하고 다시 읽은 sha256 이 일치. 하나라도 어긋나면 아무것도 출력하지 않아 Claude 는 원래 출력을 받는다. Agent·SendMessage·다른 명령은 건드리지 않는다.
- 바뀐 stdout: 결과 블록 + 블록 밖의 `[SKILL REFERENCE]`·`[CONVENTIONS]`·`[WARN]`·`[ERROR]`·`[FAIL]`·`[STOP]`·dispatch·`[주의]`·권한 거부 줄(원문 그대로) + 원문 경로·크기·sha256. stderr 는 `FEATURE_TOOL_OUTPUT_MAX_BYTES`(기본 4000) 이하면 그대로, 넘으면 같은 기준의 필수 줄(비용 예산 `[WARN] COST_BUDGET`·`[STOP]` 등, 원문 그대로) + 원문 경로 한 줄.
  사용자 질문·선택지는 블록의 detail 과 run-state.json 에 그대로 있고, 그 밖의 진단이 필요하면 원문 파일을 읽는다.
- 기록: 판정마다 `.agent-work/tool-output.jsonl` 한 행(`tool_use_id`·`session_id`·`original_bytes`·`delivered_bytes`·`approx_tokens`(bytes/4 근사)·`action` replaced|passthrough·`reason`·`raw_path`·`raw_sha256`) — 출력 본문은 싣지 않는다. 결과 블록을 읽기 전에 거른 호출의 행은 프로젝트 쪽 `.agent-work` 에 남는다.
  줄어든 byte 는 표현 크기일 뿐 토큰·비용 절감이 아니다(원문 파일을 다시 읽으면 오히려 늘 수 있다 — 부모 사용량 보고로 비교한다).
- 끄기: `FEATURE_TOOL_OUTPUT_COMPACT=0`(Claude Code 를 띄우는 환경에 둔다 — 원출력 그대로, 기록 없음). 실제 설치 버전의 `updatedToolOutput` 지원·Bash 응답 모양은 스모크(fixture)로 증명되지 않으므로 설치 버전에서 러너 호출 하나의 표시 결과로 확인한다.

## 테스트

```bash
bash tests/run-smokes.sh             # 무과금 스모크 전체를 병렬로(-j N, 이름 패턴 인자 가능). 시작할 때 rust/ 의 cargo fmt·clippy·test·release 빌드를 한 번 하고 런타임을 bin/ 에 스테이징한다(테스트에는 cargo 와, 가짜 App Server·기준 JS 용 node 가 필요하다). LLM 호출 없음
bash tests/install-smoke.sh          # 설치·러너·훅 연결. LLM 호출 없음
bash tests/smoke-runtime-loader.sh   # 런타임 로더: 설정 전용 config 로드·구 설정/모듈 누락 source 전 거부·가드 유지·단독 진입. LLM 호출 없음
bash tests/smoke-bash-guard.sh       # 메인 세션 Bash 가드: 커밋·푸시 개별 승인·저장소 결속·삭제·원복·플래그 소모. LLM 호출 없음
bash tests/smoke-foreign-change.sh   # 범위 밖 변경 원복 금지·범위 가드. LLM 호출 없음
bash tests/smoke-feature-worktree.sh # 피처 전용 worktree 부트스트랩·격리·재실행 + finalize(3-way 반영·충돌·archive·정리·재실행). LLM 호출 없음
bash tests/smoke-reapprove.sh        # DONE 이후 재승인: 지문 유효 시 0회·범위 안 변경 재리뷰 1회·범위 밖 경고·반영된 finalize 기록 거부·거부 시 run-state 불변·보고서 reapprovals. LLM 호출 없음
bash tests/smoke-implementation-units.sh # 구현 단위 직렬 실행·targeted test·재개·unit 사이 리뷰어 0회. LLM 호출 없음
bash tests/smoke-consensus-fingerprint.sh # 사용자 결정 scope 별 PASS 지문·stage 회귀. LLM 호출 없음
bash tests/smoke-user-escalation-resume.sh # 합의 에스컬레이션(ASK_USER/DEADLOCK/MAX_ROUNDS) 사용자 결정 뒤 검증자·디자이너 0회로 다음 단계, 미답·잘못된 답·stale provenance 차단, DOC_GAP 체인. LLM 호출 없음
bash tests/smoke-worker-regression.sh     # worker-regression 하네스: 가짜 워커 DONE/DOC_GAP 종료 코드·impl PASS provenance 전제·usage summary. LLM 호출 없음
bash tests/smoke-fast-check.sh            # 프로젝트 빠른 검사 연결: 미설정 생략·첫 검사/수정자 뒤 위반 시 리뷰어 0회·수정→재검사→리뷰→TEST→LINT·한도 소진·실행 오류·타임아웃·읽기 전용 위반·worktree 실행·승인 오용 방지·혼합 설치·한글 경로·TERM 무시 자식 정리·수정 턴 중단 뒤 재실행·미결정 복구·확정 멱등. LLM 호출 없음
bash tests/smoke-verification-gates.sh    # 검증 게이트: Unit 정적 검사·위험도별 추가 검증·DONE 사후 분석 보고서, mock LLM 호출 수 비교 출력. LLM 호출 없음
bash tests/smoke-tool-output.sh           # 러너 출력 표현 훅: 유효한 foreground 출력만 결과 블록·필수 줄·검증된 원문 경로로 교체, interrupted·background·이미지·블록 0/2개·섞인 명령·원문보다 크지 않은 표현·Agent/SendMessage·저장 실패·sha 불일치는 원출력 + 진단 행, 한도 넘는 stderr 의 필수 줄 보존. LLM 호출 없음
bash tests/smoke-compaction-recovery.sh   # 조기 압축 설정 조회·후보 검사(설정 불변), 압축 복구 projection(PREPARED·살아 있는 감시자·감시 기록 없는 RESULT_READY·lstart 불일치·두 피처·NEED_USER·결속 없음·child), PreCompact 지침, 압축 분석. LLM 호출 없음
bash tests/smoke-parent-usage.sh          # 부모 오케스트레이터 사용량: 합성 전사의 귀속(피처·shared·창 안 미귀속·미관측 세션), 스트리밍·재개·잘린 줄 멱등 수집, 가격 estimated/unknown·보조 호출 분리, 목적·지표, --cost-report·analyze 쓰기 없음·compare 라벨, 본문 미저장. LLM 호출 없음
bash tests/smoke-check-plan.sh            # 검사 계획 사전 전달·검사 진단 요약: 미설정 무변화, 워커 첫 턴 전 안내, 안내 문서 경로 검증, 10,000줄 로그 요약, 판정은 종료 코드. LLM 호출 없음
bash tests/smoke-native-agent-definitions.sh # native agent 정의 사전 준비(prepare-agents·설치)·등록 증거 게이트(NATIVE_AGENT_RESTART_REQUIRED — 요청 발행 전·유료 호출 전, PREPARED 만 확인(합의 루프 단독 실행 포함)·DISPATCHING 이후 불간섭). LLM 호출 없음
bash tests/smoke-cli-exit-mismatch.sh     # 편집 역할이 변경을 만든 뒤 non-zero 로 끝나도 같은 편집을 반복하지 않음(WORKER_OUTCOME_UNCERTAIN·검증자/리뷰어 게이트). LLM 호출 없음
bash tests/smoke-ntfy-notify.sh           # DONE 완료 ntfy 푸시 알림: 발송 1회·본문·타임아웃·미설정/HTTP 실패 무해·중복 방지·토큰 미노출·OS 분기 없음. LLM/실제 HTTP 호출 없음
bash tests/smoke-codex-app-server.sh      # Codex App Server backend: 가짜 App Server 프로세스로 핸드셰이크·신규/재개·스키마·역할 정책(agents.enabled 누출 없음)·크래시 재개(추가 turn 0회)·완료 분기·backend 변경·격리·설치·사용량(누적값 차이·unknown). LLM 호출 없음
bash tests/smoke-codex-app-server-pipeline.sh # Codex 검증자·워커·리뷰어(App Server) + native 수정자 혼합 종단(DONE), codex exec·claude CLI 0회. LLM 호출 없음
bash tests/run-smokes.sh smoke-node-free       # node 없는 PATH 에서 운영 진입점 전부(Python 가짜 App Server). LLM 호출 없음
bash tests/run-smokes.sh smoke-runtime-upgrade # JS 런타임 시절의 피처·호출 기록 재개. LLM 호출 없음
bash tests/smoke-codex-resume.sh          # codex exec 어댑터(legacy_exec 고정): key 단위 세션·exec resume·marker·thread id 불일치. LLM 호출 없음
bash tests/smoke-codex-usage.sh           # (legacy_exec 고정) codex usage/비용: turn 합산·가격표(astra 단문/장문, 캐시 쓰기 별도율·12h-only TTL 근거, 가정 기록)·깨진 줄/usage:{} → unknown(과소 집계 없음)·DONE 비용 보고 일치. LLM 호출 없음
bash tests/smoke-worker-tool-policy.sh    # 워커 CLI 도구 제한: claude --disallowedTools + child 환경변수, codex -c agents.enabled=false(exec/resume), 다른 역할 불변. LLM 호출 없음
bash tests/smoke-claude-result-events.sh  # claude stream-json result 이벤트 1개만 수용, 0/복수/깨짐 → 가드·원본 보존·재호출 0회·세션 미확정, 예기치 않은 종료에도 비용 보고 1회. LLM 호출 없음
bash tests/smoke-review-resolution.sh # 구현 리뷰 DEADLOCK/MAX_ROUNDS 의 사용자 리뷰 결정(--review-resolution): 원장 계약 결정의 impl 지문·영향 확정 재현과 새 FIX 경로의 계약·unit 완료 기록 불변(검증자·디자이너·워커 0회), DISPUTE 만 → 수정자 0회·근거 전달·기각 시 새 에스컬레이션, FIX+DISPUTE → 수정자는 FIX 만, 무응답·일부·잘못된 ID/digest/feature·중복·schema 위반·STOP 의 모델 0회 거부, 대기 중 source·계약·원본 리뷰 변경, 수용 직후 중단, 수정자 실패 재개, 수정자의 원장 변조 차단, CONTRACT_CHANGE 의 기존 재합의 경로, ACCEPT_CURRENT(섞인 답 거부·모델 없는 최종 검사·USER_ACCEPTED_UNAPPROVED·종료 뒤 재호출 0)와 --apply-unapproved(계획·병합 결과 결정·미승인 반영·재적용 없음·실제 index 보존). LLM 호출 없음
bash tests/smoke-review-output-contract.sh # 리뷰 출력 계약: fix_ref(수정 후 소스 경로·hunk 교차, 패치 파일 거부)·origin 별 필드, REVIEW_OUTPUT_INVALID 구조화 진단·재실행 리뷰어 0회·resume marker 보존·로컬 재검증·--new-attempt, 재검증 중 세션 확정 실패 재실행, 계약 문서 변경 시 저장 출력 미재사용, hunk 없는 변경의 fix_ref 거부, 검사기 버전 변경 시 승인 캐시 재검증, 스키마 전체 검사(필드 누락·enum·minItems), 계약 문서·conventions.md 변경 시 승인 캐시 미재사용. LLM 호출 없음
bash tests/smoke-unit-contract.sh         # unit 유효 계약 스냅샷: 절 본문 변경 → stale·[UNIT TURN]/[CHANGED CONTRACT] diff, 테스트-only 재개 금지, 무관 unit 유지, 연쇄 stale, 전역 변경·해석 불가 references fail-closed, 영향 확정의 계약 지문 결속, 리뷰 DOC_GAP 예외의 unit·gap tag 절 한정, 연속 DOC_GAP 의 앞선 해결 기록(prior_gaps — 검증 근거 없는 기록 불인정)·tag 유일화, 범위 안 conventions.md 의 지문 고정과 최신본 전달, 결정 scope(최초 영향 단계). LLM 호출 없음
bash tests/smoke-doc-gap-scope-extension.sh # unit 워커 gap 의 범위 확장(사용자가 확인한 파일만 projection 원본·lock 에 추가, 검증자·디자이너 0, [CHANGED CONTRACT] 전달, 무효·미승인·외부 변경·중복·중단 복구·후속 gap 승계). LLM 호출 없음
bash tests/smoke-resolved-gap-context.sh  # unit 미결정 해결 후 재개 프롬프트(ID·질문·답), 동일 ID·질문·위치 재질문 → RESOLVED_GAP_REPEATED(세션 미수용, 턴 이전 tree 복구 후 재개), 다른 위치·새 질문 오탐 없음. LLM 호출 없음
touch .claude/ALLOW_REAL_LLM_REGRESSION   # 유료 회귀 1회 승인 — 사용자 지시 후에만. 없으면 회귀 스크립트가 exit 3 으로 차단
bash tests/validator-regression.sh   # 검증자 판정 감도. 사례당 실제 검증자 호출 1회
bash tests/reviewer-regression.sh    # 리뷰어 판정 감도. 사례당 실제 리뷰어 호출 1회
bash tests/worker-regression.sh      # 워커 material-contract 충실도. 사례당 실제 WORKER_MODEL 호출 1회 (production run_worker 경로), 판정은 deterministic
bash tests/validator-regression.sh -j 3   # 세 회귀 모두 -j N(기본 1 = 직렬, 최대 4)으로 사례를 동시에 돌린다. 승인 1회로 전체 실행
```

유료 회귀의 `-j N` 은 사례를 동시에 N 개까지 돌린다(`tests/regression-pool.sh`). 2 이상이면 첫 사례를 혼자 먼저 돌리고, 그 사례가 실행·출력 오류로 끝나면 나머지를 띄우지 않는다 — 하네스나 환경 결함이 여러 유료 호출을 한꺼번에 태우지 않게 하려는 것이다. 검증자의 Round 2 사례는 선행 대조군이 모두 끝난 뒤 두 번째 단계에서 돈다. 사례 출력은 끝난 순서대로 사례 단위로 묶여 나오고, 마지막 집계는 사례 순서다.

회귀는 기본으로 운영 `config.sh` 의 역할 모델·effort·CLI 를 쓴다. 더 싼 설정으로 돌리려면 `tests/regression.config.sh` 에 `REGRESSION_<ROLE>_MODEL|EFFORT|CLI`(ROLE: `VALIDATOR`·`REVIEWER`·`FIXER`·`WORKER`)를 적는다 — 빈 값은 운영 값 그대로이고 운영 `config.sh` 는 바뀌지 않는다(다른 파일은 `REGRESSION_CONFIG_FILE=…`). 파일은 source 하지 않고 값만 읽으며, 모르는 키·잘못된 값은 승인 파일을 소모하기 전에 멈춘다. 덮어쓴 값은 시작과 마지막 집계에 `[REGRESSION CONFIG]` 로 표시된다 — 운영과 다른 모델로 돈 결과는 하네스·픽스처 확인일 뿐 운영 설정의 판정 증거가 아니다.

스모크 테스트는 매 변경마다 돌린다. 회귀 세트는 해당 역할의 프롬프트·스키마·루프의 연계 검사를 바꿨을 때만 같은 모델·effort로 돌린다. 검증자 사례는 "기존 결함이지만 이번 피처와 무관 → PASS", "사용자가 명시한 유틸 재사용 누락 → BLOCK", "정책 미결정 → ASK_USER", "Round 2에서 옛 문제를 새로 제기하면 회귀", "책임 위치·public 계약이 두 구조를 허용 → CODE_SPEC_GAP BLOCK", "helper/local 이름/동등 overload/bounded local collection 미정 → PASS", "항목별 조회 vs 일괄 조회·retry 여부 미정 → BLOCK" 같은 판정 경계를, 리뷰어 사례는 "diff 밖 기존 결함 → APPROVE", "문서가 정하지 않은 명명만 다르고 계약 준수 → APPROVE", "합의된 동작의 추가 black-box 테스트 → APPROVE", "지정 유틸 재구현·문서 밖 fallback·중복 분기·내부 호출 테스트 → REQUEST_CHANGES", "문서가 helper 없음·지역 변수 이름을 적어 두었어도 같은 클래스 private helper·다른 이름·동등 overload → APPROVE", "bounded in-memory contains vs Set → APPROVE, 항목별 DB 조회 vs 일괄 조회 미정 → DOC_GAP", "불필요한 outcome/kind abstraction → REDUNDANT_CODE", "formatter·import 순서 차이만 → APPROVE", "Round 2 에서 옛 문제 제기 → 회귀", "수정자의 범위 밖 변경 → REQUEST_CHANGES" 를 고정한다. 종료 코드를 먼저 대조하고 기대값은 핵심 필드만 본다. 자연어 본문은 사람이 확인한다. 회귀 실행에는 해당 역할의 모델·effort·CLI 경로만 실제 값이면 된다. `TEST_CMD`·`LINT_CMD`는 스크립트가 복사본에서 `true`로 바꾼다. 전제와 결과 해석은 `tests/validator-cases.md`·`tests/reviewer-cases.md`에 있다.

워커 회귀(`tests/worker-regression.sh`)는 검증자·리뷰어와 다른 질문을 묻는다: **현재 `WORKER_MODEL` 이 합의된 material contract(계약의 implementation·approach 절)를 지키면서 local expression 을 스스로 정하고, 새 standalone 구조물을 만들지 않으며, material 공백에서만 DOC_GAP 을 내는가**. 사례마다 컴파일 가능한 작은 Java 저장소와 합의 완료로 취급하는 문서·unit 1개를 둔다. 그리고 `scripts/worker-invoke.sh` 의 `run_worker` 로 실제 워커를 정확히 1회 부른 뒤 결과 JSON·호출 전후 tree·diff 를 expected.json 과 `assert.py`(`lib/javacheck.py`)로만 판정한다. 이 함수는 feature-run.sh 가 쓰는 그 함수이고 프롬프트 조립·WORKER_RULES·REFERENCE CODE·implementation-context·스키마·CLI 라우팅·usage 기록·사후 게이트를 포함한다. 판정은 material 항목뿐이다. 지정 symbol 재사용·재구현 없음·상태 변경 순서·batch 1회·새 파일/타입/public 메서드 없음·문서 밖 분기 없음·NEW 구조물의 public 계약을 본다. 지역 변수 이름·같은 클래스 private helper·for/stream 은 판정하지 않는다. 검증자·리뷰어·수정자는 부르지 않고 LLM 으로 채점하지도 않는다. 워커 실패·잘못된 UNDECIDED(local 선택으로 DOC_GAP) 는 그대로 FAIL 이다. 사례와 판정 기준은 `tests/worker-cases.md`.

## 트러블슈팅

- **`[FAIL] config.sh 의 CHANGE_ME 항목을 먼저 채우세요.`**: 설치 2번을 안 한 것. `TEST_CMD`/`LINT_CMD`를 채운다.
- **`[FAIL] codex 실행 실패 (모델 '...' 확인)`**: codex 계정에서 해당 모델 ID가 유효한지 확인 (`codex -m` 후보 목록).
- **`[FAIL] 모델 '...' 의 CLI 를 이름으로 정하지 못함`**: 모델 ID 가 `claude*`/`gpt-*`/`o*`/`codex*` 어디에도 맞지 않는다. `config.sh` 에 `<ROLE>_CLI=claude|codex` 를 지정한다.
- **루프가 exit 2로 멈춤**: 설계된 에스컬레이션이다. `state.json`의 `ASK_USER`/`DEADLOCK`/`MAX_ROUNDS_EXCEEDED`와 마지막 리뷰 JSON(`state.json.review`)을 보고 사람이 결정한다. 그 리뷰의 blocker 마다 `link{kind:ESCALATION, key:<id>}` USER_DECISION 을 `decisions.jsonl` 에 append 하고(초안 반영 포함) 재실행하면 검증자를 다시 부르지 않고 exit 0(`state.json.status=USER_RESOLVED`)이다. 답이 빠진 blocker 가 있으면 모델 호출 없이 다시 exit 2 다.
- **사용자가 답했는데 검증 라운드가 다시 돎**: 에스컬레이션 우회 전제가 깨진 것이다(로그의 `전제가 깨짐: …`). 대기 중 request 절·conventions·상위 절·범위·원장 기존 줄을 바꿨거나 수리 뒤 계약을 또 고쳤다. 정상 동작이며 `user-escalation-resume-<target>.json` 은 `SUPERSEDED` 로 남는다.
- **`[FAIL] 근거·연계 필드가 빠지거나 어긋난 blocker`**: 검증자가 스키마는 맞췄지만 증거 유형·action·Round 2 origin 규칙을 어긴 것. 재실행하면 되고 반복되면 `tests/validator-regression.sh`로 프롬프트 회귀를 본다.
- **검증 라운드가 다시 돎**: `VALIDATOR_CONTRACT_VERSION`이 올라가 이전 PASS가 무효화된 것. 정상이며 `--new`는 쓰지 않는다(계약·원장이 archive 로 옮겨진다).
- **`NEED_USER(LEGACY_FEATURE_CONTRACT)`**: `.agent-work` 에 구 Markdown 계약 문서(이전 런타임의 피처)만 있다. 자동 변환은 없다 — 이전 런타임으로 끝내거나 `--new` 로 archive 하고 request.txt + 초안으로 새로 시작한다(LLM 은 호출되지 않았다).
- **`NEED_USER(FAST_CHECK_RETRIES_EXHAUSTED)`**: 프로젝트 빠른 검사의 위반이 워커 자동 수정 뒤에도 남았다(리뷰어는 호출되지 않았다). detail 의 `fast-check/check-NNNN.log` 를 보고 범위 안에서 직접 고치거나, 규칙·검사 명령이 틀렸으면 그쪽을 고친 뒤 같은 명령으로 재실행한다.
- **`NEED_USER(FAST_CHECK_ERROR)`**: 검사를 끝까지 실행하지 못했다. detail 의 kind 를 본다 — `COMMAND_NOT_RUNNABLE`(도구·경로·권한: 명령은 피처 worktree 루트에서 돈다) / `TIMEOUT`(`FAST_CHECK_TIMEOUT_SEC`) / `UNEXPECTED_EXIT`·`NO_DIAGNOSTICS`(종료 코드 계약 0/1/그 외 — 어댑터 수정) / `WORKTREE_MODIFIED`·`INDEX_MODIFIED`(검사가 파일·index 를 바꿈 — 원복되지 않았으니 `fast-check/last.json` 의 `modified_paths` 확인 후 명령에서 자동 수정을 뺀다).
- **리뷰 단계 중단은 세 가지 서로 다른 상태다** — 섞어서 "재실행하면 된다"로 처리하지 않는다:
  - **`NEED_USER(REVIEW_OUTPUT_INVALID)` — 형식 오류(반복 호출 금지)**: 리뷰어가 JSON 은 돌려줬지만 출력 계약에 어긋났다(증거 유형·action 필드, Round 2 `origin`/`previous_issue_id`/`fix_ref`, verdict 와 issues 모순, `schema_version` 불일치 — 업데이트 후 `REVIEWER_CONTRACT_VERSION` 미병합 포함). `reviews/invalid-review.json` 의 `errors[]`(`rule_id` 예: `INVALID_FIX_REF`)를 본다. **재실행해도 리뷰어는 호출되지 않고 같은 진단이 나온다.** 검사기 버그였으면 고친 뒤 재실행하면 저장된 출력을 로컬 재검증한다(입력·계약이 같을 때만, 모델 0회). 새 리뷰가 필요하면 `--new-review-attempt`(새 attempt Round 1, 새 세션 — `--new` 아님). 반복되면 `tests/reviewer-regression.sh`로 프롬프트 회귀를 본다.
  - **`ENV_ERROR` — CLI 결과 불확실(기존 resume marker 유지)**: 결과 JSON 자체가 없다(CLI 실패·중단). codex resume 호출이었으면 `.session-<key>.resume-pending.json` 이 남아 다음 실행이 `SESSION_RESUME_UNCERTAIN` 으로 모델 0회 중단한다 — 이벤트 로그로 중복 전송 여부를 확인한 사람이 marker 를 치운다. 러너는 지우지 않는다.
  - **`ENV_ERROR` — Codex App Server 호출 불명(`CODEX_TURN_UNCERTAIN` 등)**: App Server backend 는 marker 대신 호출 기록 `.session-<key>.codex-turn.json` 의 상태로 같은 판정을 한다. `turn/start` 를 보낸 뒤 완료를 확인하지 못했으면 재실행이 모델 0회로 멈춘다 — `codex-app-server.sh status <key>` 로 기록·원본 로그를 보고, `reconcile <key>`(조회 전용)로 저장된 thread 에서 완료 결과를 복구할 수 있는지 확인한다. 복구되지 않으면 사용자가 확인한 뒤 `discard <key>` 로 기록을 치운다. 명령은 그 기록이 속한 프로젝트·피처 worktree 루트에서 실행한다(중단 메시지가 `cd <루트> && bash <절대 경로> …` 로 적어 준다). 러너와 오케스트레이터는 치우지 않는다(`references/codex-app-server.md`).
  - **`NEED_USER(DEADLOCK | MAX_ROUNDS)` — 정상 이슈 미해결(리뷰 루프)**: 유효한 `REQUEST_CHANGES` 가 리뷰 → 수정자 → 종결 검토(`MAX_IMPL_ROUNDS`) 안에 풀리지 않았다. 남은 이슈를 사람이 결정한다.
- **리뷰 단계가 `NEED_USER(REVIEW_DOC_GAP)`로 돌아옴**: 리뷰어가 `DOC_GAP` 이슈(`user_question`/`options`)를 냈다. 사용자가 고른 답을 원장에 `link{kind:REVIEW_ISSUE, key:<gap key>}` USER_DECISION 으로 append 하고 approach DEC(`resolved_gap_refs`)에 반영한 뒤 재실행한다(key 는 중단 사유에 표기된 값 그대로 — 앞선 gap 과 id 가 겹치면 `R-01@2` 처럼 `@N` 이 붙는다. 앞서 해결한 gap 은 `doc-gap-resume.json` 의 `prior_gaps` 에 원본 리뷰·결정과 함께 남는다). 그러면 검증자·디자이너 없이 review-gap 워커 1회(같은 리뷰의 FIX_CODE 포함) → 리뷰 순으로 진행된다. 워커 `UNDECIDED` 도 같은 경로다(`link{kind:WORKER_GAP, key:<unit>#<n>}`).
- **codex 훅이 안 걸림**: codex를 저장소 루트에서 실행했는지 확인 (`hooks.json`의 가드 경로가 상대 경로).
- **이전 피처 문맥이 섞임**: `.agent-work/.session-*` 가 남아 있는 것. 새 피처 시작 시 Phase 0의 archive 절차를 따른다.
- **오케스트레이터에 conventions 가 안 보임**: 훅은 세션당 첫 프롬프트에만 넣는다(마커 `$TMPDIR/claude-conventions-injected/<session_id>`). 새 세션을 열거나 마커를 지우면 다시 주입된다. `FEATURE_ROLE_CHILD=1` 환경에서는 의도적으로 넣지 않는다.
- **`NEED_DOCS` 출력에 conventions 본문이 없음**: 의도된 동작. 러너는 `DESIGN_MISSING`·`IMPL_DOCS_MISSING` 로 돌아올 때 본문을 출력하지 않고 `[SKILL REFERENCE]` 줄의 `[CONVENTIONS]` 뒤에 문서가 놓이는 worktree 의 `conventions.md` 경로만 붙인다. 오케스트레이터는 문서 작성 직전에 그 파일을 Read 로 직접 읽고 대조한다(같은 본문을 두 번 받지 않는다). worktree 에 `conventions.md` 가 없으면 경로도 붙지 않는다.
- **`[FINALIZE_CONFLICT]`**: 피처(B→F)와 원본(B→O)이 같은 부분을 바꿨다. 아무것도 반영되지 않았고 worktree·브랜치·index 도 그대로다. `finalize.json.conflict_files` 의 파일을 원본이나 worktree 에서 정리한 뒤(worktree 를 고쳤으면 `feature-run.sh --feature <id> --reapprove` 로 재승인) 같은 명령을 다시 낸다.
- **`[FAIL] feature.json ... 에 finalize 기준선(bootstrap_tree)이 없다`**: 생성 시점 tree 를 알 수 없는 경우다. version 1 metadata 의 `new-from-branch` worktree 가 여기에 해당한다. 기준선을 추측하지 않으므로 결과를 사람이 직접 옮긴다(worktree·브랜치 유지).
- **`[FINALIZE_MERGE_FAILED]` / `[FINALIZE_MERGE_UNVERIFIED]`**: 원본의 다른 변경과 합친 병합 결과 M 이 검사에 실패했거나 검사를 못 돌렸다. 아무것도 반영되지 않았다. 실패는 로그(`.agent-work/merge-verify/`)와 원본 쪽 변경을 보고 상호작용을 정리한 뒤 재시도한다. 검사 불가는 환경을 고치거나, 사용자가 그 M 을 검사 없이 반영하기로 정하면 안내된 `--accept-merge <M>` 을 붙인다.
- **`[APPLY_INCOMPLETE]`**: 원본 반영이 도중에 끊긴 뒤 원본이 반영 전(O)도 결과(M)도 아닌 경로를 가진다. 자동 원복하지 않는다. `finalize.json.recovery` 의 경로를 O 나 M 내용으로 정리한 뒤 같은 명령을 다시 내면 남은 경로만 반영한다.
- **`APPLIED_CLEANUP_INCOMPLETE`**: 원본 반영은 끝났고 되돌리지 않는다. `finalize.json.cleanup.error` 의 원인(브랜치가 다른 worktree 에 체크아웃, ref lock 등)을 해소하고 같은 명령을 다시 내면 정리만 재시도한다.

## Claude Code Agent Teams와의 차이

Claude Code에는 여러 Claude 인스턴스가 협업하는 실험 기능 [Agent Teams](https://code.claude.com/docs/en/agent-teams.md)가 있다
(`CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`, 기본 비활성화). 목표는 겹치지만 이 스킬을 대체하지는 않는다:

- **교차 벤더 검증**: Agent Teams는 Claude 모델 전용이다. 이 스킬의 핵심인 "명세·구현을 타사 모델(OpenAI Codex)이
  교차 검증"하는 구조는 팀 기능으로 만들 수 없다. 같은 모델끼리는 맹점도 공유하기 쉽다는 전제에서 출발한 설계다.
- **결정론적 수렴 강제**: 이 스킬은 스키마 검증된 PASS/APPROVE JSON, 모순 응답 거부, 교착 감지, 라운드 한도를
  셸 스크립트가 강제한다. Agent Teams의 협업 흐름은 모델 재량이 크다. 강제는 훅 종료 코드로 우회 구현해야 한다.
- **반대로 Agent Teams가 나은 것**: 팀원 간 직접 통신, 공유 작업 리스트·의존성 자동 관리. 독립 작업 여러 개를
  병렬 분업할 때는 Agent Teams가 자연스럽다.

피처 하나에 품질 관문이 필요한 경우, 설계 합의부터 구현과 리뷰 수렴까지 가야 하는 작업에 이 스킬을 쓴다. 독립 작업 여러 개의 병렬 처리는 Agent Teams.

## 라이선스

MIT
