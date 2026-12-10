# 설치 상세와 업데이트

기본 절차는 [README 의 설치 절](../README.md#설치)이다. 이 문서는 `install.sh` 의 검증, 설정 파일 소유권, 훅 등록, 구 설치 이관을 다룬다.

## `install.sh` 가 하는 일

- 설치할 때만: Rust toolchain(rustup·cargo, 버전은 `rust/rust-toolchain.toml` 이 고정). `install.sh` 가 소스의 `rust/` 를 `cargo build --locked --release` 로 한 번 빌드해 두 실행 파일(`feature-contract`, `feature-codex-app-server`)과 `runtime-manifest.json` 을 `.claude/skills/feature/bin/` 에 두고, 활성 파일을 바꾸기 전에 manifest, SHA-256, 대상 OS/arch·`--runtime-info` 를 검증한다.
  - 빌드된 런타임이 있으면 `./install.sh --runtime-dir <dir> <대상>` 으로 빌드만 건너뛴다(검증은 같다).
  - 빌드·검증이 실패하면 기존 설치, `config.sh`, 진행 중 산출물은 그대로다.
- 파이프라인 실행에는 Rust, Cargo, Node.js, npm, 네트워크가 필요 없다(native, legacy, app_server 모두). 실행 파일은 설치 루트 기준 절대 경로로 부르고 PATH 에서 찾지 않는다. 실행 파일이 없거나 바뀌었으면 러너·App Server 사전 검사가 모델 호출 전에 `RUNTIME_ARTIFACT_INVALID` 로 멈추며, 이때는 `install.sh` 를 다시 실행한다. 무결성 검사는 manifest 대조와 실행 호환성 확인이며 서명 수준의 보호가 아니다.
- 플랫폼: 빌드와 스모크는 macOS arm64(aarch64-apple-darwin)에서만 실행했다. macOS x86_64·Linux x86_64/aarch64(WSL 포함)·Windows Git Bash 는 실행하지 않아 미검증이다. 다른 OS/arch 용으로 빌드된 실행 파일은 검증에서 거부된다(`target`).
- 이전 설치의 `config.sh` 에 남은 `CODEX_APP_SERVER_NODE_BIN` 은 읽지 않는다(실행을 막지도 node 를 돌리지도 않는다). `install.sh` 가 한 번 안내하며, 그 줄은 지워도 된다.

## 설정 파일

- `CLAUDE_BACKEND="native"` 면 `install.sh` 가 이 값으로 `.claude/agents/feature-<역할>.md` 를 이미 만들어 둔다(`[OK] native Agent 정의 준비`). 모델·effort 를 바꿨으면
  이 프로젝트에서 Claude Code 세션을 열기 전에 `bash .claude/skills/feature/scripts/native-agent-bridge.sh prepare-agents` 로 정의를 다시 맞춘다. 이미 열려 있는 세션은 재시작한다.
  이 순서를 건너뛰면 러너가 첫 모델 호출 전에 `NATIVE_AGENT_RESTART_REQUIRED` 로 멈추고 재시작을 요구한다.
- `config.sh` 는 사용자 설정 전용이다. 런타임(헬퍼·계약/포맷 버전 상수·경로 초기화·설정 가드)은 `scripts/lib/` 에 있고 `scripts/lib/bootstrap.sh` 가 이 파일을 읽는다.
  그래서 런타임·버전 상수만 바뀐 업데이트는 `config.sh` 병합이 필요 없다. 기존 `config.sh` 는 보존되고, 소스 템플릿과 다르면 `config.sh.new` 가 새 선택 설정의 설명·기본값 참고용으로 놓인다(`[INFO]`, 수동 단계 아님).
- 모델별 지원 effort가 다르므로 모델과 effort를 함께 맞춘다. 실제 허용 여부는 각 CLI가 검증한다.
- 빈 값이나 `CHANGE_ME`가 남으면 config.sh 가드가 스크립트 실행을 거부한다(예외: 프로젝트 명령을 실행하지 않는 조회 전용 `codex-app-server.sh status|preflight|hooks` 는 `TEST_CMD`/`LINT_CMD` 의 `CHANGE_ME` 를 넘어간다).
- **기존 설치의 backend**: `install.sh` 는 기존 `config.sh` 를 덮어쓰지 않는다. `CLAUDE_BACKEND`, `CODEX_BACKEND` 줄이 없는 설정은 기본값 `native`, `app_server` 로 돈다(설치가 `[INFO]` 로 알린다).
  `claude -p`, `codex exec` 로 시작한 진행 중 피처는 자동으로 옮겨 가지 않고 `SESSION_CLI_MISMATCH`/`SESSION_BACKEND_MISMATCH` 로 멈춘다. 그 피처를 마치려면 `legacy_cli`/`legacy_exec` 를 명시한다.
- App Server 를 쓰기 전에 `bash .claude/skills/feature/scripts/codex-app-server.sh preflight` 로 codex 호환성과 설치된 런타임 실행 파일을 확인한다. 런타임 분리 이전의 `config.sh`(런타임 코드·버전 상수가 든 것) 위에는 새 스크립트가 설치되지 않는다. 아래 "구 설치 이관" 절을 따른다.

## 스킬 파일 교체와 훅 등록

- 기존 설치를 갱신할 때 `.claude/hooks/inject_conventions.sh` 가 구버전(매 UserPromptSubmit 마다 `conventions.md` 전체 주입)이면
  `install.sh` 가 `[WARN]` 과 함께 `inject_conventions.sh.new` 를 둔다. 새 훅은 interactive 오케스트레이터 세션당 첫 프롬프트에만 주입하고
  (`session_id` 별 마커, `$TMPDIR/claude-conventions-injected/`), 파이프라인 child Claude(`FEATURE_ROLE_CHILD=1`)에는 주입하지 않는다.
  child 는 `run_readonly_json_role`/`run_edit_role` 이 conventions 를 이미 명시 전달하므로 훅까지 넣으면 turn 마다 중복 cache read 가 생긴다.
  커스터마이즈가 없으면 `.new` 로 덮어쓰면 된다.
- `install.sh` 는 `SKILL.md`, `prompts/`, `schemas/`, `scripts/`(런타임 모듈 `scripts/lib/` 포함), `references/` 를 한 단위로 스테이징한 뒤 교체한다. `SKILL.md` 가 가리키는
  `references/*.md` 가 소스에 하나라도 없거나 비어 있으면 아무것도 교체하지 않고 실패한다(성공 메시지 없음). `references/` 가 없던 구버전 설치는
  업데이트 때 새로 배포되며 `config.sh`, `core_rules.md`, 훅 스크립트 보존 정책은 그대로다. 설치 뒤 참조 문서가 사라지면 러너가 exit 1 로 시작을 거부한다.
- **압축 복구 훅**: `.claude/hooks/compact_recovery.sh` 를 `SessionStart` 의 `"matcher": "compact"` 로 등록한다(기본 `settings.json` 에 포함). 기존
  `settings.json` 은 덮어쓰지 않으므로, 미등록이면 `install.sh` 가 `[WARN]` 과 추가할 항목을 출력한다. 등록하지 않으면 압축 뒤 복구 지침이 주입되지 않는다.
  이 훅은 `inject_conventions.sh` 의 세션당 1회 정책을 바꾸지 않고, 압축 직후 1회만 "SKILL.md 와 현재 단계의 참조 문서를 디스크에서 다시 읽으라" 는
  지침을 넣는다. conventions 는 본문을 싣지 않고 경로만 알려 준다. 훅 출력이 10,000자를 넘으면 전체 대신 파일 경로와 앞부분 미리보기만 전달되므로
  긴 conventions 가 조용히 잘리지 않게 크기와 무관하게 다시 읽게 한다. 피처 worktree(`feature/*`)가 없으면 프로젝트 루트 파일 경로를, 있으면 worktree 사본
  경로(최대 20개)를 알려 준다(어느 피처가 진행 중인지는 훅이 고르지 않는다). `install.sh` 는 이 훅이 `SessionStart` 에 있어도 `matcher` 가 `compact` 가
  아니면 미등록으로 본다. 별도 `CLAUDE.md`/`AGENTS.md` 는 필요 없다.
- 압축된 세션(`session_id`)이 러너 시작 기록(`parent-sessions.jsonl`)·native 요청의 dispatch/소유 세션·이어가기 기록으로 피처에 결속돼 있으면, 이 훅은 위 일반 지침 대신
  `scripts/feature-recovery.sh` 의 짧은 projection 을 낸다: 피처 id, worktree, run-state, pending native 요청, 이어가기(살아 있는 감시자 여부), 다음 허용 행동, 마지막
  `[SKILL REFERENCE]` 줄, 결정 원장, conventions 경로. PREPARED 는 dispatch 한 번, 살아 있는 감시자가 있으면 재실행·재dispatch 없이 대기, 감시자 없는 RESULT_READY 는
  같은 러너 명령 한 번이다. 다만 사용자 취소(이번 감시 세대의 `.cancel`, `STOPPED/CANCELLED`), 부모 세션 종료(`OWNER_SESSION_GONE`), 다른 세션 소유 요청은
  이보다 먼저 판정해 dispatch·재실행 없이 사용자에게 보고하고 묻게 한다(재실행은 새 감시 세대를 열어 취소를 푼다). 결속 피처가 여럿이면 모두 나열하고 사용자에게 확인하게 한다(임의로 고르지 않는다). projection 은 기록을 쓰지 않고 승인, 합의, 체크포인트를
  만들지 않는다. 압축 요약은 사용자 승인이 아니며, 판정은 러너 게이트가 한다. 계약 원문, 테스트 로그, 역할 결과는 싣지 않는다.
- **PreCompact 훅**: `.claude/skills/feature/scripts/hooks/precompact.sh` 를 `PreCompact`(matcher 없음)로 등록한다(기본 `settings.json` 에 포함, 미등록이면
  `install.sh` 가 `[WARN]` 과 항목을 출력). 결속 피처의 상태 줄을 압축 요약에 글자 그대로 남기라는 지침만 내고(10,000자 미만) 압축을 막지 않는다. PostCompact 는
  결정 제어가 없어 쓰지 않는다. 압축은 전사의 `compact_boundary` 로 관측한다. 실제 Claude Code 의 훅 전달 시점·요약 반영은 스모크(fixture)로 증명되지 않으므로
  설치 버전에서 `/compact` 뒤 첫 응답의 주입 문맥으로 확인한다.

## 구 설치 이관 (런타임 분리 이전 `config.sh`)

런타임이 `scripts/lib/` 로 분리되기 전의 설치는 `config.sh` 안에 헬퍼 본문과 버전 상수를 갖고 있다. `install.sh` 는 대상 `config.sh` 를 먼저 판정한다
(소스 저장소의 `scripts/lib/config-layout.sh`, 대상 런타임은 로드하지 않는다). 아래 둘 중 하나라도 있으면 분리 이전 설정이다.

- 런타임 함수 이름의 정의 줄(`name() …` / `function name …`). 이름은 `scripts/lib/` 모듈이 정의하는 함수 전부다(`render_prompt`·`role_backend` 등, 분리 이전의 모든 `config.sh` 가 정의한다)
- 런타임 소유 이름의 대입: `FEATURE_RUNTIME_CONTRACT_VERSION`, `VALIDATOR_CONTRACT_VERSION`, `REVIEWER_CONTRACT_VERSION`, `REVIEW_CHECKER_VERSION`, `CONSENSUS_CHECKPOINT_VERSION`, `REVIEW_CHECKPOINT_VERSION`, `PROJECT_ROOT`, `FEATURE_SKILL_DIR`(`export` 형태 포함)

주석·설정 대입·`source ~/.secrets` 같은 줄, 런타임 이름이 아닌 사용자 함수, 여러 줄 설정 문자열 안의 함수 모양 줄(예: `TEST_CMD` 안의 `run_checks() {`)은 판정하지 않는다.
판정은 줄 단위다(Bash 파서가 아니다). 여러 줄 문자열이라도 줄 첫머리가 위 이름의 정의·대입이면(예: `PROJECT_ROOT=… ./run-tests` 로 시작하는 줄) 위반으로 보고 그 줄을 보여 준다. `env PROJECT_ROOT=…` 처럼 쓰거나 스크립트 파일로 옮긴다.
로더는 `config.sh` 를 읽은 결과도 본다. 문법 오류, `return N`, 마지막 명령의 실패로 0 이 아닌 값이 나오면 로드가 멈춘다(`[ -f F ] && source F` 로 끝내지 말고 `if [ -f F ]; then source F; fi`).
`set -e` 없이 로드하면 로더의 `[FAIL]` + exit 1 이고, `set -e` 호출자(러너·루프)는 그 자리에서 셸이 원래 종료 코드로 끝난다(예: `return 7` → exit 7, 로더의 `[FAIL]` 없음). 분리 이전 설정이면 `install.sh` 는 활성 코드를 하나도 바꾸지 않고 exit 1 로 멈춘다.
`config.sh` 는 그대로 두고 이관용 `config.sh.new`(설정 전용 템플릿)와 안내(위반 줄 목록 포함)를 출력한다. 자동 병합은 하지 않는다. 절차:

1. 진행 중인 피처를 먼저 마치거나 수리한다(아래 호환성 제한). 실행 중인 러너가 있으면 설치하지 않는다.
2. 백업: `cp .claude/skills/feature/config.sh .claude/skills/feature/config.sh.pre-runtime-split`
3. 이관(둘 중 하나):
   - (i) `config.sh.new` 를 새 `config.sh` 로 삼고 기존 사용자 값(모델, effort, CLI, backend, 명령, 한도, 경로, 알림, 환경 변수 표현식)을 그대로 옮긴다.
   - (ii) 기존 `config.sh` 에서 위반 줄을 지운다. `# 헬퍼` 구분선 이하 전부, 검증자·리뷰어 계약 버전·체크포인트 포맷 버전 블록, `PROJECT_ROOT`·`FEATURE_SKILL_DIR` 두 줄.
4. **backend 줄이 없던 설정**: `config.sh.new` 는 소스 템플릿 그대로(`native`, `app_server`)다. 기존 `config.sh` 에 backend 줄이 없어도 기본값 `native`, `app_server` 로 돈다.
   `claude -p`, `codex exec` 로 진행 중인 피처를 마쳐야 하면 `CLAUDE_BACKEND="legacy_cli"`, `CODEX_BACKEND="legacy_exec"` 를 직접 명시한다.
5. `install.sh` 를 다시 실행한다. 판정을 통과할 때까지 활성 코드는 바뀌지 않는다.

**호환성 제한.** 지문 계산식, 입력, 버전 값은 바뀌지 않으므로 기존 완료 피처, 합의 PASS, 완료 unit, 리뷰 승인 기록은 그대로 유효하다. 미수용 native 요청만 예외다.

- 구 런타임이 발행하고 아직 수용되지 않은 native 요청(`.agent-work/native-agent/pending.json`)은 브리지 파일의 해시가 바뀌어 새 런타임의 수용 단계에서 `NATIVE_STALE_REQUEST` 로 거부된다(자동 재발행·discard 없음).
  업데이트 전에 같은 명령을 재실행해 수용까지 끝내거나, 사용자 결정으로 기존 `redispatch`/`discard` 절차를 밟는다.
  `install.sh` 는 대상 저장소의 모든 worktree 에서 미수용 `pending.json` 이나 살아 있는 러너 락(`.runner.lock/pid`)을 찾으면 활성 코드를 바꾸기 전에 `[FAIL]` 로 멈춘다.
  거부를 감수하고 설치하려면 `./install.sh --allow-inflight <대상>` 으로 실행한다(경고만 낸다).
- 완료 불명 Codex App Server turn 은 종전 정책대로 막힌다. 업데이트 전에 `bash .claude/skills/feature/scripts/codex-app-server.sh status` 로 확인·수리한다.
- 이 검사는 설치 시작 시점의 사전 검사일 뿐 락이 아니다. 검사 직후 시작한 러너는 막지 못하므로 설치하는 동안에는 러너를 시작하지 않는다.
  WORK_DIR 평가나 worktree 목록 조회가 실패하면 `--allow-inflight` 와 무관하게 설치를 멈춘다.
