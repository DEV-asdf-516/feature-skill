# feature-skill

Claude Code용 다중 에이전트 합의 파이프라인 스킬.

복잡한 피처 하나를 설계 합의, 구현 계약 합의, 구현, 리뷰, 최종 테스트 순서로 처리한다. 각 단계는 역할이 분리된 AI 실행이 맡고, 단계 사이의 판정과 전환은 셸 스크립트 러너가 맡는다.

- 계약이 검증자와 합의되기 전에는 구현을 시작하지 않는다. 합의가 막히면 사용자 결정으로 진행한다.
- 리뷰어의 승인과 최종 테스트 통과가 모두 있어야 `DONE` 이다.
- 자동으로 풀 수 없는 문제는 사용자에게 돌아온다.
- 결과를 원본에 반영하는 일, 커밋, 푸시는 각각 사용자가 지시할 때만 한다.

## 역할

| 역할 | 설정 | 하는 일 |
|---|---|---|
| **오케스트레이터** | 대화 중인 Claude Code 세션의 모델 | 요구 해석, 계약 초안 작성, 사용자 질문과 결과 보고 |
| **러너** | `scripts/feature-run.sh` (모델 없음) | 단계 연결, 판정 검사, 재개, 테스트와 린트 실행 |
| **디자이너** | `DESIGN_REVISION_MODEL` / `DESIGNER_EFFORT` | 검증자가 BLOCK 한 계약만 수정 |
| **검증자** | `VALIDATOR_MODEL` / `VALIDATOR_EFFORT` | 계약에 구현을 막을 사유가 있는지 판정 (읽기 전용) |
| **워커** | `WORKER_MODEL` / `WORKER_EFFORT` | 합의된 계약대로 구현. 계약에 빈 곳이 있으면 `DOC_GAP`/`USER_DECISION` 으로 되돌림 |
| **리뷰어** | `REVIEWER_MODEL` / `REVIEWER_EFFORT` | 구현에 최종 검증을 막을 사유가 있는지 판정 (읽기 전용) |
| **수정자** | `FIXER_MODEL` / `FIXER_EFFORT` | 리뷰어가 낸 `FIX_CODE` 이슈만 수정 |

### 실행 backend

모델 ID 가 실행 계열을 정한다. `claude*` 는 Claude, `gpt-*`/`o*`/`codex*` 는 Codex 다. 이름으로 정할 수 없는 모델은 프로젝트 설정 `config.sh` 의 `<ROLE>_CLI=claude|codex` 로 지정한다.

| 설정 | 기본값 | 실행 방식 | 레거시 값 |
|---|---|---|---|
| `CLAUDE_BACKEND` | `native` | 메인 Claude Code 세션의 native Agent | `legacy_cli` (`claude -p`) |
| `CODEX_BACKEND` | `app_server` | 러너가 띄운 로컬 `codex app-server` | `legacy_exec` (`codex exec`) |

레거시 값은 그 방식으로 시작한 피처를 마칠 때와 회귀 테스트에만 쓴다. 진행 중인 피처의 세션은 backend 를 바꿔도 옮겨 가지 않는다. 설정 줄이 없거나 비어 있으면 기본값을 쓴다.

- **native**: 러너가 요청을 만들고 exit 42 로 돌아오면 메인 세션이 Agent 를 호출한다. 결과가 준비되면 감시자가 러너를 자동으로 재개한다. 검증자, 워커, 리뷰어의 `SubagentHandback` 은 JSON 객체 하나인지 검사한 뒤 받는다. Agent 가 띄운 백그라운드 명령이 남아 있으면 중간 종료를 결과로 받지 않고 기다린다. 상세는 [native-agent.md](.claude/skills/feature/references/native-agent.md).
- **app_server**: 한 번의 러너 실행 안에서 호출이 끝난다. 전송 뒤 완료를 확인하지 못한 호출은 자동으로 다시 보내지 않는다. 상세는 [codex-app-server.md](.claude/skills/feature/references/codex-app-server.md).

backend 별 실모델 검증 기록은 [model-verification.md](docs/experiments/model-verification.md)에 있다.

## 파이프라인

```mermaid
flowchart TD
    P0["Phase 0 · 오케스트레이터\nfeature-run.sh --new → 요구 원문(request.txt)\n+ 설계 계약 초안(contract-draft.toon). 모호하면 사용자에게 질문"] --> P1
    P1["설계 합의 (러너)\n검증자 검토 ↔ 디자이너 ACCEPT/REJECT\nPASS + blocking 0건까지"] --> P15
    P15["구현 계약 (러너가 NEED_DOCS 반환)\n--contract-draft 초안에 implementation(무엇)\n+ approach(어떻게, REQUIRED/DELEGATED)\n+ units(기능 단위 분할) 작성\n→ 검증자와 같은 루프로 합의"] --> P2
    P2["구현 (러너) — 구현 단위 직렬 실행\n피처당 하나의 워커 세션이 unit 턴을 이어 감\nunit 턴마다: 구현(material contract 는 그대로, local expression 은 워커가 선택)\n→ targeted test(실패 시 같은 세션에 unit 범위 수정→재테스트)\nunit 별 리뷰 없음. Unit N 완료 전에는 N+1 시작 안 함. 병렬 없음. 다음 unit 시작 권한은 러너만"] --> P3
    P3["리뷰 수렴 (러너)\n리뷰어 게이트(읽기 전용) → 수정자는 FIX_CODE 만\nRound 2 는 종결 검토. APPROVE + 이슈 0건까지\n(선택) FAST_CHECK_CMD 설정 시 리뷰어 호출 직전마다 프로젝트 빠른 검사\n위반이면 리뷰어 0회 → 워커 수정 → 재검사"] --> P4
    P3 -.DOC_GAP → 사용자 결정 → review-gap 워커 → 리뷰.-> ESC
    P4["최종 검증 (러너)\n승인 지문 → TEST_CMD/LINT_CMD → 지문 재확인"] -->|통과| DONE["DONE → 오케스트레이터 보고\n(커밋은 사용자 지시 시 수정자에게 위임)"]
    P4 -->|실패| P2R["워커 1회 수정 → 재리뷰\n(MAX_TEST_RETRIES 회)"] --> P3
    P2 -.승인된 구현 근거 원문은 같은 unit에서 재개.-> P2
    P2 -.미확정 DOC_GAP 및 USER_DECISION.-> ESC
    P1 -.ASK_USER/교착/라운드 초과.-> ESC["사용자 에스컬레이션"]
    P15 -.ASK_USER/교착/라운드 초과.-> ESC
    ESC -.설계 blocker 전부에 사용자 답 → USER_RESOLVED, 설계 검증자 재호출 없음.-> P15
    ESC -.구현 문서 blocker 전부에 사용자 답 → USER_RESOLVED, 구현 문서 검증자 재호출 없음.-> P2
    P3 -.-> ESC
    P4 -.재시도 소진.-> ESC
```

### 계약

계약의 정본은 `.agent-work/feature-contract.json` 하나다. 오케스트레이터가 TOON 초안을 쓰면 러너가 검사해 정본으로 받는다.

| 절 | 내용 |
|---|---|
| `request`, `design` | 요구와 설계: API·데이터 계약, 에러, 불변식, 수용 기준 |
| `implementation` | 바꿀 파일과 연산(생성·수정), symbol, 호출 관계, 테스트할 동작 |
| `approach` | 구현 결정. 반드시 지킬 것은 REQUIRED, 워커가 정할 것은 DELEGATED |
| `units` | 기능 단위 분할과 단위별 테스트 명령 |

구현 계약이 파일 삭제를 요구하거나 실제 파일·unit 소유와 맞지 않으면 모델을 부르기 전에 거부한다.

중단되면 러너 결과의 `[NEXT ACTION]`과 실행 조건을 먼저 확인한다. 질문이 있으면 미답 항목만 전달하고, 출력된 파일에 실제 답을 채워 `--apply-decision` 명령을 한 번 실행한다. 사용자가 승인한 unit별 추가 파일은 답의 `scope_extension`에 한 번만 적는다. `NO_PROGRESS`면 입력이나 근거가 바뀔 때까지 멈춘다. [답 적용 절차](.claude/skills/feature/references/exit-states-resume.md)와 [설계 근거](docs/design.md)를 참고한다.

### 재개와 안전장치

중단된 피처는 같은 명령으로 다시 실행한다. 러너가 산출물과 지문을 대조해 재개 지점을 정한다. 다음 상황에서는 자동으로 진행하거나 되돌리지 않는다.

- **완료된 unit 앞의 계약이 바뀜**: 다시 실행해야 하는 unit 뒤에 완료된 unit 이 있으면 `UNIT_CHECKPOINT_CHAIN_STALE` 로 멈춘다. 뒤 unit 은 앞 unit 의 옛 결과 위에 작성됐으므로 재사용하지 않는다. 계약을 고치기 전에 `--contract-impact` 로 영향을 확인한다. 이미 멈췄으면 `--contract-impact --json` 이 복구 계획과 다음 명령을 보여 준다. 승인하면 현재 코드에서 검사를 통과한 unit 은 유지하고 나머지만 다시 실행한다. 승인한 권한으로 끝나지 않으면 후속 계획을 제시한다.
- **구현 중 범위 밖 파일이 필요함**: unit 워커의 `DOC_GAP` 해결에 필요한 파일은 사용자가 정확한 목록을 승인한 경우에만 범위에 더한다. 이 확장에는 검증자 재합의가 필요 없다. 설정, 훅, 검사 정책처럼 허용되지 않는 경로는 거부한다.
- **리뷰 결정 기록이 손상됨**: 대기 중인 결정을 읽을 수 없으면 `REVIEW_ESCALATION_CORRUPT` 로 멈추고 새 유료 리뷰를 시작하지 않는다. 코드 변경으로 새 리뷰 attempt 가 열리면 이전 사용자 결정은 참고 이력으로 넘어가고, 리뷰어는 현재 코드로 다시 판정한다.
- **승인 뒤 코드가 바뀜**: 재리뷰 없이 끝내지 않는다.
- **범위 밖 변경이나 불확실한 실행 결과**: 변경을 보존하고 사용자에게 보고한다.

각 장치의 동작은 [design.md](docs/design.md#신뢰성-장치), 종료 사유별 복구 절차는 [exit-states-resume.md](.claude/skills/feature/references/exit-states-resume.md)에 있다.

### 종료 코드

| exit | status | 뜻 |
|---|---|---|
| 0 | `DONE` | 리뷰 승인과 최종 테스트 통과 |
| 0 | `USER_ACCEPTED_UNAPPROVED` | 사용자가 리뷰 미승인 코드를 수용. `DONE` 이 아니다 |
| 1 | `ENV_ERROR` | CLI 나 환경 오류 |
| 2 | `NEED_USER` | 사용자 결정 필요. 사유는 reason 에 적힌다 |
| 3 | `NEED_DOCS` | 오케스트레이터가 계약 초안을 쓰거나 고칠 차례 |
| 42 | `NATIVE_AGENT_REQUIRED` | 메인 세션이 native Agent 를 호출할 차례 |

## 요구사항

- [Claude Code](https://claude.com/claude-code) CLI 와 OpenAI Codex CLI. 둘 다 로그인 상태여야 한다.
- `jq`, `uuidgen`, `envsubst`(gettext). macOS 에서는 `brew install jq gettext`.
- git 저장소인 대상 프로젝트.
- 설치와 업데이트 때만 Rust toolchain(rustup, cargo). 버전은 `rust/rust-toolchain.toml` 이 고정한다.

파이프라인 실행에는 Rust 와 Node.js 가 필요 없다. 빌드와 스모크는 macOS arm64 에서만 실행했고 다른 플랫폼은 미검증이다.

## 설치

런타임은 사용자마다 한 번 설치하고, 프로젝트에는 설정과 훅만 둔다. 업데이트도 한 번이면 준비된 모든 프로젝트의 새 피처에 적용된다.

1. 이 저장소에서 설치 스크립트를 실행한다. `main` 커밋을 빌드하고 검증해 `~/.local/share/feature-skill` 에 설치한 뒤, 지정한 프로젝트를 준비한다.

   ```bash
   ./install.sh /path/to/target-project
   ```

   어느 단계가 실패해도 이미 설치된 버전과 프로젝트의 기존 파일은 바뀌지 않는다. 빌드된 런타임이 있으면 `--runtime-dir <dir>` 로 빌드를 건너뛴다. `~/.claude/skills/feature` 에 다른 스킬이 이미 있으면 그대로 두고 알린다. 바꾸려면 `--replace-entry` 를 붙인다.

2. 출력의 `[다음 단계]` 를 처리한다. 기존 `.claude/settings.json` 과 `.codex/hooks.json` 은 고치지 않으므로, 빠진 훅이 있거나 깨우기 훅의 `timeout` 이 짧으면(종전 설치의 4200) 고칠 내용이 출력된다. 절차는 [설치 문서](docs/installation.md)의 "깨우기 훅의 timeout" 에 있다.

3. 대상 프로젝트의 `.claude/feature/config.sh` 에서 `CHANGE_ME` 를 채우고 역할별 모델을 확인한다.

   ```bash
   TEST_CMD="<프로젝트 테스트 명령>"    # 예: "npm test", "./gradlew test"
   LINT_CMD="<린트·빌드 검증 명령>"
   ```

4. 모델이나 effort 를 바꿨으면 대상 프로젝트에서 Agent 정의를 만든다. 그다음 열려 있는 Claude Code 세션을 재시작한다.

   ```bash
   feature-skill exec native-agent-bridge.sh prepare-agents
   ```

   `feature-skill` 을 찾지 못하면 `~/.local/share/feature-skill/bin/feature-skill` 로 실행한다.

5. Codex 호환성을 확인한다. 모델은 호출하지 않는다.

   ```bash
   feature-skill exec codex-app-server.sh preflight
   ```

   편집 역할(워커, 디자이너, 수정자)을 Codex 모델로 돌리면 Codex 에서 프로젝트와 `worker_guard.sh` 훅도 신뢰해 둬야 한다.

6. (선택) 저장소 루트에 `conventions.md` 를 두면 모든 역할에 전달된다. 워커 전용 규칙은 `.claude/hooks/core_rules.md` 에 적는다.

### 프로젝트 추가, 업데이트, 되돌리기

| 명령 | 동작 |
|---|---|
| `feature-skill init [project]` | 프로젝트를 준비한다. 없는 파일만 만든다. `--plan` 은 할 일만 출력 |
| `feature-skill update [ref]` | 소스 저장소의 커밋(기본 `main`)을 설치하고 기본 버전으로 바꾼다. fetch 는 하지 않는다 |
| `feature-skill rollback [version]` | 설치된 이전 버전을 다시 기본으로 쓴다 |
| `feature-skill rebind --feature <id> [--apply]` | 멈춘 피처를 새 버전으로 옮긴다. `--apply` 가 없으면 조회만 하고, 적용에는 승인 파일이 필요하다 |
| `feature-skill status` | 설치된 버전과 현재 프로젝트의 상태를 보여 준다 (읽기 전용) |

피처는 시작할 때의 버전에 결속된다. 진행 중인 피처가 있어도 업데이트할 수 있고, 그 피처는 시작한 버전으로 계속 돈다. 고친 런타임이 필요한 멈춘 피처는 [승인을 받아 옮길 수 있다](docs/installation.md#멈춘-피처의-재결속). 상세와 복구 절차는 [installation.md](docs/installation.md)에 있다.

### 종전 설치 이관

예전 `install.sh` 로 스킬 전체를 복사한 프로젝트는 `feature-skill init` 이 한 번 옮긴다. 옛 파일은 지우지 않고 `.agent-work/archive/` 아래에 보관한다. 종전 설치로 시작한 피처가 남아 있으면 `MIGRATION_HELD` 로 미루고 종전 설치가 그대로 동작한다. 먼저 `--plan` 으로 확인한다. [이관 절차](docs/installation.md#종전-설치의-이관)를 본다.

## 사용

Claude Code 세션에서 "feature" 또는 "피처"를 명시해 요청한다. 사소한 수정이나 단일 파일 변경에는 쓰지 않는다.

```
피처: 주문 취소 API 추가하고 재고 원복까지 처리해줘
```

피처마다 전용 worktree `../<repo>-feature-<id>` 와 브랜치 `feature/<id>` 를 쓴다. 원본의 미커밋 변경도 시작 상태에 포함되며 원본 작업 트리는 바뀌지 않는다. 서로 다른 피처는 동시에 실행할 수 있다.

### 러너 명령

보통은 오케스트레이터가 실행한다. 아래 옵션은 프로젝트 안에서 `feature-skill run --feature <id>` 뒤에 붙인다. 피처가 결속된 버전의 러너가 실행된다.

| 옵션 | 동작 |
|---|---|
| (없음) | 시작 또는 재개 |
| `--new` | 이전 산출물을 보관하고 처음부터 시작 |
| `--worktree <dir> --branch <name>` | `--feature` 대신 worktree 와 브랜치를 직접 지정 |
| `--contract-show` | 계약 정본을 TOON 으로 출력 (읽기 전용) |
| `--contract-draft` | 정본을 수정용 초안 `contract-draft.toon` 으로 내보냄. 다음 실행이 수용. `--replace-draft` 를 붙이면 남아 있던 초안을 보관하고 새로 쓰고, `--from-candidate <파일>` 을 붙이면 범위 변경으로 거부된 디자이너 candidate 를 초안으로 쓴다 |
| `--contract-impact` | 지금 재실행하면 다시 도는 합의와 unit, 초안의 구조 오류, 결정이 미치는 unit 을 미리 보기 (모델 호출과 프로젝트 검사 없음) |
| `--contract-impact --json` | 위 미리 보기와 같은 계산의 변경 계획(판정·계획 ID·영향·조치)만 JSON 으로 출력 |
| `--contract-change-apply <계획 ID>` | 워커 진입 뒤 계약 변경을 사용자가 승인한 계획대로 적용 (모델 호출 없음, `.claude/ALLOW_CONTRACT_CHANGE` 에 그 ID 필요) |
| `--contract-change-hold` | 차단된 변경 후보(초안과 ledger 뒤 원장 줄)를 `contract-change/held/` 로 보관 |
| `--contract-change-restore <보관본>` | 보관 뒤 원장·ledger·초안·기준 sha 가 그대로이고 보관본 파일이 보관 기록과 같을 때만 보관본을 되돌림(충돌하면 아무것도 바꾸지 않음, 한 보관본은 한 번만) |
| `--supersede-doc-gap <피처:gap event_id:체크포인트 sha>` | 대기 중인 DOC_GAP 체크포인트 하나를 옮기지 않고 SUPERSEDED 로 닫기 (기록 보존, `.claude/ALLOW_CONTRACT_CHANGE` 에 그 대상 — 사용자 승인 뒤) |
| `--apply-decision <파일>` | [계약과의 양립 여부](.claude/skills/feature/references/pipeline-contracts.md#답-적용-입력---apply-decision)를 확인하고 원장·TOON·선택적 범위 확장 요청을 준비한다. 충돌 시 `DECISION_CONTRACT_CONFLICT`로 보류한다. 수용 후 모델 호출 가능 |
| `--record-decision <파일>` | 러너가 물은 질문(합의 쟁점, 구현 중 미결정)에 대한 사용자 답을 원장에 기록 (모델 호출 없음). 채울 입력은 멈출 때 출력된다 |
| `--cost-report [--json]` | 피처 비용 조회 (읽기 전용) |
| `--review-resolution <파일>` | 구현 리뷰 교착에 대한 사용자 결정 제출 |
| `--new-review-attempt` | 리뷰만 새 attempt 로 시작 |
| `--finalize` | `DONE` 결과를 원본에 커밋 없이 반영하고 worktree 정리 |
| `--finalize-diagnose` | 이미 반영한 결과와 지금 원본을 대조 (읽기 전용) |
| `--reapprove` | `DONE` 뒤 바뀐 코드를 다시 리뷰·검증 (유료) |
| `--apply-unapproved [--plan]` | 사용자가 수용한 미승인 결과를 원본에 반영. `--plan` 은 계획만 출력 |
| `--resolve-conflict <경로>=feature\|source` | `--apply-unapproved` 의 충돌 경로마다 쓸 쪽을 지정. 모든 충돌 경로에 필요 |
| `--accept-merge <tree>` | 검사하지 않은 병합 결과를 반영하기로 결정. `--finalize` 또는 `--apply-unapproved` 와 함께 사용 |

### 완료 뒤 반영

`DONE` 뒤 오케스트레이터가 반영 여부를 묻는다. 승인하면 `--finalize` 가 피처 변경을 원본 작업 트리에 3-way 로 합친다. 브랜치, HEAD, index 는 바꾸지 않고 커밋도 하지 않는다. 충돌이 있으면 아무것도 반영하지 않고 `FINALIZE_CONFLICT` 로 멈춘다. 상세는 [done-finalize.md](.claude/skills/feature/references/done-finalize.md).

변경분을 페이지로 보려면 원본 저장소의 Claude Code 세션에서 `/feature-patch <id>` 를 실행한다. 파일별 diff 와 다운로드 버튼이 있는 비공개 claude.ai 페이지를 만들고, 다시 실행하면 같은 URL 을 갱신한다.

### 진행 상황 보기

러너가 `feature-live` 로그 창을 자동으로 연다. 직접 열려면 별도 터미널의 피처 worktree 에서 실행한다.

```bash
feature-skill exec feature-live --root "$(git rev-parse --show-toplevel)"
```

### Feature Watch

등록한 모든 프로젝트의 피처 상태를 메뉴 막대에서 보는 macOS 앱이다. 답변이 필요한 피처와 오류를 먼저 보여 주고, 켜 두면 새로 생길 때마다 알림을 보낸다. 피처를 실행하거나 답하지 않고 읽기만 한다. 앱은 런타임과 따로 빌드한다.

```bash
cargo install tauri-cli --version ^2 --locked
bash apps/feature-watch/scripts/install.sh   # ~/Applications/Feature Watch.app
feature-skill watch                          # 앱 열기
feature-skill watch --json                   # 앱 없이 같은 판정을 JSON 으로
```

빌드, 우클릭 메뉴, 저장 위치, 읽는 파일은 [feature-watch.md](docs/feature-watch.md)에 있다.

## 설정

설정은 프로젝트의 `.claude/feature/config.sh` 에 있고 각 항목의 설명도 그 파일에 있다. 프로젝트마다 독립적이며 업데이트가 덮어쓰지 않는다. 알림 변수만 셸 환경에 둔다.

### 라운드 한도

```bash
MAX_SPEC_ROUNDS=1    # 합의 수정 라운드. design 과 impl 에 각각 적용
MAX_IMPL_ROUNDS=1    # 구현 리뷰의 수정 라운드
MAX_TEST_RETRIES=1   # 최종 테스트 실패 시 워커 재수정 횟수
```

마지막 수정도 다시 검토하므로 검증자와 리뷰어는 최대 설정값 + 1회 호출된다. 위 값이면 합의 단계마다 검증자 2회와 디자이너 1회, 리뷰 attempt 하나에 리뷰어 2회와 수정자 1회다.

### Codex 실행 제한

| 설정 | 기본값 | 동작 |
|---|---|---|
| `CODEX_APP_SERVER_RPC_TIMEOUT_SEC` | 120 | 서버 응답 대기 한도(초). `turn/start` 응답이 없으면 완료 불명으로 멈춘다 |
| `CODEX_APP_SERVER_TURN_TIMEOUT_SEC` | 0 (한도 없음) | turn 완료 대기 한도(초). 넘으면 재전송 없이 완료 불명으로 멈춘다 |
| `CODEX_APP_SERVER_WHITESPACE_RUN_LIMIT` | 2000 | 최종 메시지에 공백만 이만큼 이어지면 turn 을 중단하고 결과를 쓰지 않는다. 0 이면 끈다 |

### 프로젝트 빠른 검사

`FAST_CHECK_CMD` 를 설정하면 리뷰어를 부르기 직전마다 프로젝트의 검사 명령을 실행한다. 위반이 있으면 리뷰어를 부르지 않고 워커가 먼저 고친다. 명령은 `0` 정상, `1` 위반, 그 외 실행 오류로 끝나야 하고 파일을 바꾸면 안 된다. 예시와 어댑터는 [checks.md](docs/checks.md)에 있다.

### 계약 작성 계획 · 프로젝트 계약 preflight

`CONTRACT_PREFLIGHT_CMD` 를 설정하면 구조 검사를 통과한 구현 계약을 수용하기 직전에 프로젝트의 명령을 한 번 실행한다. 생성 파일이 활성 검사마다 어떻게 처리되는지, 계약이 가정한 API 가 실제와 맞는지처럼 프로젝트만 아는 것을 확인한다. 계약을 쓰는 반환마다 실제 검사와 역할 권한을 적은 `contract-plan.json` 도 자동으로 만든다. 명령 계약과 정책 경로 선언은 [checks.md](docs/checks.md)에 있다.

### 검증 게이트

| 설정 | 실행 시점 | 용도 |
|---|---|---|
| `UNIT_CHECK_CMD` | unit 마다 테스트 직전 | 변경 파일의 lint 와 국소 규칙 |
| `RISK_VERIFY_CMD` | 리뷰 승인 뒤, `TEST_CMD` 직전 | 변경의 위험도 판정과 추가 검증 |
| `BASELINE_CHECK`(기본 1) | 첫 유료 호출 전, 워커 진입 때 | 구현 전 코드가 테스트와 린트를 통과하는지 명령마다 확인 |
| `REQUIRED_CHECKS` | 시작 시 | 빠지면 안 되는 검사가 설정됐는지 확인 |

기준선 사전 검사만 기본으로 켜져 있고 나머지는 선택 사항이다. 기준선에서 이미 실패하면 모델 호출 0회로 멈춘다(`BASELINE_CHECK_FAILED`). 고칠지, 계약 범위에 넣을지, `BASELINE_CHECK=0` 으로 끌지는 사용자가 정한다. 끄면 `[CHECKS]` 줄에 `BASELINE=OFF` 가 나오고 기존 실패는 검사하지 않은 것이 된다. 기존 프로젝트 config 에 `BASELINE_CHECK="${BASELINE_CHECK:-0}"` 줄이 있으면 그 값을 따르고, 러너는 config 를 고치지 않는다. 명령 계약과 예시는 [checks.md](docs/checks.md)에 있다.

### 비용과 세션

- **비용 예산**: `FEATURE_MAX_COST_USD`, `ROLE_MAX_COST_USD` 를 넘으면 다음 유료 호출 전에 멈춘다. 이미 진행 중인 호출은 막지 못하므로 지출이 예산을 넘을 수 있다. 금액은 API 표준 요금 환산 추정치이며 실제 청구액과 다를 수 있다.
- **워커 세션 교체**: 컨텍스트가 상한에 닿으면 unit 경계에서 새 세션으로 바꾼다. `WORKER_SESSION_ROTATE_POLICY=cost` 는 예상 비용도 비교한다.
- **전달량 절약**: 워커와 리뷰어가 같은 세션에서 이미 받은 규칙·conventions·역할 고정 지시·참조 코드·검사 계획(리뷰어는 계약 payload 포함)은 새 unit·새 라운드·러너 재실행에도 다시 보내지 않고 사본 경로만 알린다. 판단 근거는 수용된 호출의 전달 기록이며, 세션 교체·압축(또는 압축 여부를 알 수 없음)·내용 변경 뒤에는 다시 보낸다. 리뷰 Round 2+ 는 직전 리뷰·처분·수정 diff 를 먼저 읽는다. 블록별 전달량과 역할별 도구 출력은 `post-run-report.json` 에 남는다(bytes 는 토큰이 아니다).

사용량 기록의 형식, 예산 정책, 조기 압축은 [telemetry.md](docs/telemetry.md), 교체 기준은 [design.md](docs/design.md#구현-단위implementation-unit-직렬-실행), 교체 상한의 비용 비교 실험은 [worker-rotation-cost.md](docs/experiments/worker-rotation-cost.md)에 있다.

### ntfy 완료 푸시 알림

`DONE` 이 되면 [ntfy](https://ntfy.sh) 로 푸시 알림을 한 번 보낸다. 휴대폰의 ntfy 앱에서 토픽을 구독하고, 러너를 실행하는 환경에 변수를 설정한다.

```bash
export NTFY_TOPIC="<추측하기 어려운 토픽 이름>"   # 비어 있으면 보내지 않는다
export NTFY_URL="https://ntfy.sh"                # 선택. 자체 서버 주소
export NTFY_TOKEN="tk_..."                       # 선택. 보호 토픽 인증
export NTFY_TIMEOUT=5                            # 선택. HTTP 제한 시간(초)
```

공개 서버에서는 토픽 이름을 아는 누구나 알림을 볼 수 있다. 토픽과 토큰은 저장소에 적지 않으며 로그에도 남지 않는다. 본문에는 프로젝트명, 피처 id, 상태, 완료 시각, 반영 승인 대기 여부가 들어간다. 발송에 실패해도 `DONE` 결과는 바뀌지 않는다. 같은 피처를 재실행해도 다시 보내지 않고, `--new` 로 시작한 피처는 새로 보낸다.

## 테스트

```bash
bash tests/run-smokes.sh        # 무과금 스모크 전체. cargo 와 node 필요
bash tests/run-smokes.sh install-smoke     # 설치와 훅 연결만
bash tests/run-smokes.sh --quick           # 빠른 핵심 사례
bash tests/run-smokes.sh --affected        # 기준점 이후 바뀐 파일이 닿는 사례(정할 수 없으면 전체)
bash tests/run-smokes.sh smoke-native-continuation.sh:C13   # 사례 하나가 든 묶음만
```

실행 중에는 30초마다 진행 상황을, 끝나면 로그 디렉터리에 작업별 시간·CPU 를 담은 `run.json` 을 남긴다. 프로파일·사례 분할·측정 절차는 [testing.md](docs/testing.md)에 있다.

실제 모델을 부르는 유료 회귀는 역할의 프롬프트나 스키마를 바꿨을 때만, 승인 파일을 만든 뒤 실행한다. 개별 테스트와 회귀 절차는 [testing.md](docs/testing.md)에 있다.

## 구조

이 저장소는 런타임의 소스다. 설치하면 커밋 하나가 버전 디렉터리 하나가 된다.

```
.claude/skills/feature/     런타임 본체: SKILL.md, config.sh(설정 템플릿), scripts/, prompts/, schemas/, references/, agents/, templates/
.claude/skills/feature-patch/   변경분 페이지 스킬
.claude/hooks/              Claude Code 훅 구현과 core_rules.md
.codex/                     Codex 훅과 워커 가드
rust/                       계약 도구, Codex App Server, Feature Watch 관찰 런타임 소스
apps/feature-watch/         Feature Watch 메뉴 막대 앱(Tauri 2, 런타임과 따로 빌드)
tests/                      무과금 스모크와 유료 회귀
docs/                       사용자와 개발자용 상세 문서
install.sh                  첫 설치(update 와 init 을 차례로 실행)
feature-live                실시간 로그 뷰어
```

문구는 `prompts/`, 판정 필드는 `schemas/`, 루프 정책은 `scripts/` 에서 고친다. 파일별 역할은 [structure.md](docs/structure.md)에 있다.

## 문서

| 문서 | 내용 |
|---|---|
| [SKILL.md](.claude/skills/feature/SKILL.md) | 오케스트레이터 행동 계약 |
| [references/](.claude/skills/feature/references/) | 런타임 계약과 복구 절차의 원문 |
| [docs/installation.md](docs/installation.md) | 공용 런타임, 프로젝트 준비, 업데이트, 이관, 복구 |
| [docs/checks.md](docs/checks.md) | 선택 검사 설정과 예시 |
| [docs/telemetry.md](docs/telemetry.md) | 산출물, 사용량, 비용 예산, 압축, 러너 출력 |
| [docs/feature-watch.md](docs/feature-watch.md) | Feature Watch 앱과 `feature-skill watch` 의 빌드, 설치, 사용 |
| [docs/design.md](docs/design.md) | 설계 근거와 신뢰성 장치 |
| [docs/structure.md](docs/structure.md) | 파일별 역할 |
| [docs/testing.md](docs/testing.md) | 스모크와 유료 회귀 |
| [docs/troubleshooting.md](docs/troubleshooting.md) | 증상별 해결 방법 |
| [docs/experiments/](docs/experiments/) | 실모델 검증 기록과 비용 실험 |
| [CHANGELOG.md](CHANGELOG.md) | 변경 이력 |

## Claude Code Agent Teams와의 차이

[Agent Teams](https://code.claude.com/docs/en/agent-teams.md)는 여러 Claude 인스턴스가 협업하는 Claude Code 의 실험 기능이다.

- 이 스킬은 Claude 와 Codex 모델을 섞어 서로 검증하게 할 수 있다. Agent Teams 는 Claude 모델만 쓴다.
- 이 스킬은 판정 형식, 라운드 한도, 교착 감지를 스크립트가 강제한다. Agent Teams 의 협업 흐름은 모델의 재량이 크다.
- Agent Teams 는 팀원 간 직접 통신과 공유 작업 목록을 제공해 독립 작업 여러 개를 나눠 처리하기에 알맞다.

품질 관문이 필요한 피처 하나에는 이 스킬을, 독립 작업의 병렬 처리에는 Agent Teams 를 쓴다.

## 라이선스

MIT
