# 설치, 업데이트, 이관

기본 절차는 [README 의 설치 절](../README.md#설치)이다. 이 문서는 공용 런타임의 저장소, 프로젝트 준비, 업데이트와 되돌리기, 종전 설치의 이관, 복구를 다룬다.

런타임은 사용자마다 한 번만 설치한다. 프로젝트에는 설정과 작은 위임 파일만 있고, 피처는 시작할 때의 런타임 버전에 결속돼 끝까지 그 버전으로 돈다.

| 명령 | 하는 일 | 바꾸는 곳 |
|---|---|---|
| `./install.sh [project]` | 첫 설치. 소스 저장소를 기록하고 `update` 를 실행한다. 프로젝트를 주면 `init` 까지 한다 | 저장소, 진입 문서, (주면) 프로젝트 |
| `feature-skill update [ref]` | 커밋을 새 버전으로 설치하고 기본 버전으로 바꾼다 | 저장소, 진입 문서 |
| `feature-skill init [project]` | 프로젝트를 준비한다. 종전 설치가 있으면 옮긴다 | 그 프로젝트 |
| `feature-skill rollback [version]` | 설치된 다른 버전을 기본으로 바꾼다 | 저장소의 기본 버전 링크 |
| `feature-skill status [--json]` | 저장소와 현재 프로젝트의 상태를 보여 준다 | 없음(읽기 전용) |

`feature-skill` 은 `~/.local/share/feature-skill/bin/feature-skill` 이다. `~/.local/bin` 디렉터리가 있고 같은 이름이 비어 있으면 그곳에 링크를 만든다. PATH 에 없으면 전체 경로로 부른다.

`/feature` 진입 문서, 훅, 이관한 프로젝트의 옛 스크립트 경로는 `feature-skill entry`, `feature-skill run`, `feature-skill exec`, `feature-skill hook` 을 부른다. 깨우기 훅이 끝난 뒤의 후속 대기는 `feature-skill wait` 로 안내된다. 이 명령들은 피처가 결속된 버전을 고른 뒤 그 버전의 프로그램을 실행한다. 사람이 쓸 때는 다음 두 형태면 된다.

```bash
feature-skill run --feature <id> [러너 옵션]        # 러너 실행
feature-skill exec <스크립트> [인자]                # 단독 명령. 예: feature-skill exec codex-app-server.sh status
```

## 저장소

```
~/.local/share/feature-skill/
├── current -> versions/<id>     기본 버전. 새 피처가 쓴다
├── previous -> versions/<id>    직전 기본 버전. rollback 이 쓴다
├── versions/<id>/               설치된 버전. id 는 <커밋>-<os>-<arch>
├── bin/feature-skill            명령의 시작점
├── source.json                  소스 저장소의 경로
├── staging/                     설치 중인 버전
└── lock/                        update 와 rollback 의 잠금
```

- 위치는 `FEATURE_SKILL_HOME` 으로 바꾼다. 없으면 `${XDG_DATA_HOME:-~/.local/share}/feature-skill` 이다. 바꿨으면 Claude Code 를 띄우는 환경에도 같은 값이 있어야 한다. 훅이 같은 저장소를 찾아야 하기 때문이다.
- 버전 디렉터리는 읽기 전용이고 설치 뒤에는 쓰지 않는다. `release-manifest.json` 에 모든 파일의 경로, SHA-256, 권한이 있다. 러너와 단독 명령은 시작할 때마다 디렉터리 전체를 이 목록과 대조한다. 무결성 검사이며 서명 수준의 보호는 아니다.
- 설치된 버전을 지우는 명령은 없다. `status` 의 "결속" 은 지금 프로젝트에서 보이는 피처만 보여 준다. 다른 프로젝트의 피처가 쓰는 버전일 수 있으므로 지우기 전에 프로젝트마다 확인한다.
- 파이프라인 실행에는 Rust, Cargo, Node.js, npm 이 필요 없다. 실행 파일은 버전 디렉터리의 절대 경로로 부르고 PATH 에서 찾지 않는다.

## 첫 설치

`./install.sh [--runtime-dir <dir>] [--replace-entry] [project]` 는 세 단계를 차례로 한다. 한 단계가 실패하면 다음 단계를 실행하지 않는다.

1. 저장소에 소스 저장소 기록이 없으면 이 체크아웃을 적는다. 이미 있으면 기록된 저장소를 그대로 쓴다.
2. 기록된 소스 저장소의 `main` 커밋을 설치한다. `feature-skill update` 와 같다.
3. `project` 를 주면 그 프로젝트를 준비한다. `feature-skill init` 과 같다.

필요한 것은 `git`, `jq`, Rust toolchain(rustup, cargo)이다. Rust 버전은 `rust/rust-toolchain.toml` 이 고정한다. 빌드된 런타임(실행 파일 둘과 `runtime-manifest.json`)이 있으면 `--runtime-dir <dir>` 로 빌드만 건너뛴다. 검증은 같다.

**진입 문서.** 설치는 `~/.claude/skills/feature` 와 `~/.claude/skills/feature-patch` 에 짧은 공용 문서를 둔다. `CLAUDE_CONFIG_DIR` 을 쓰면 그 아래다. 같은 이름의 다른 스킬(디렉터리, 파일, 링크)이 있으면 그대로 두고 `[WARN]` 으로 알린다. 그동안 `/feature` 는 공용 런타임을 쓰지 않는다. `feature-skill update --replace-entry` 가 기존 항목을 `~/.claude/feature-skill-backup/` 아래로 옮기고 공용 문서를 설치한다. 링크면 링크 자신만 옮긴다.

## 프로젝트 준비

`feature-skill init [project]` 는 **없는 파일만** 만든다. 생략하면 현재 저장소다. `--plan` 을 붙이면 할 일만 출력하고 아무것도 바꾸지 않는다.

| 만드는 것 | 내용 |
|---|---|
| `.claude/feature/config.sh` | 프로젝트 설정. 이 파일이 있으면 준비된 프로젝트다 |
| `.claude/hooks/` 의 넷, `.claude/skills/feature/scripts/hooks/` 의 둘 | 훅 위임 파일. 결속된 버전의 훅을 부른다 |
| `.claude/hooks/inject_conventions.sh`, `pre_bash_guard.sh`, `core_rules.md` | 프로젝트가 소유하는 훅과 워커 규칙 |
| `.claude/settings.json` | Claude Code 훅 등록 |
| `.codex/hooks.json`, `.codex/hooks/worker_guard.sh` | Codex 훅 등록과 워커 가드 |
| `.claude/agents/feature-<역할>-<내용 id>.md` | 지금 설정의 native Agent 정의 |
| `.gitignore` 의 `.agent-work/` 한 줄 | 없을 때만 더한다. `WORK_DIR` 을 바꿨어도 필요하다 |

이미 있는 `settings.json` 과 `hooks.json` 은 고치지 않는다. 빠진 등록이 있으면 추가할 항목을 그대로 출력한다. 커밋과 스테이징도 하지 않는다. 다시 실행해도 바뀌는 파일이 없다.

끝에 사용자가 할 일이 나온다.

1. `.claude/feature/config.sh` 의 필수 설정을 채운다. `CHANGE_ME` 나 빈 값이 있으면 러너가 시작하지 않는다.
2. `[WARN]` 으로 나온 훅 등록과 위임 파일, Codex 가드를 처리한다.
3. 이 프로젝트에서 열려 있는 Claude Code 세션을 다시 시작한다(같은 대화를 재개하면 된다). 훅과 Agent 정의는 세션을 시작할 때 읽힌다.
4. 편집 역할(워커, 디자이너, 수정자)을 Codex 모델로 돌리면 Codex 에서 이 프로젝트를 신뢰하고 `.codex/hooks.json` 의 훅을 검토해 승인한다. 명령이 대신 승인하지 않는다.

linked worktree 는 자기 `.claude/feature/config.sh` 가 있으면 그것을, 없으면 main working tree 의 것을 쓴다. 피처 worktree 는 항상 원본의 설정을 쓴다. 프로젝트 목록은 어디에도 모아 두지 않는다.

### 설정 파일

- `config.sh` 는 사용자 설정 전용이다. 런타임 함수와 버전 상수는 버전 디렉터리의 `scripts/lib/` 에 있다. 어떤 명령도 있는 설정 파일을 고치지 않는다.
- 선택 설정은 줄이 없으면 피처가 쓰는 버전의 기본값으로 동작한다. 빈 값은 사용자가 정한 값으로 본다. 새 버전이 필수 설정을 더했는데 프로젝트에 없으면 러너가 설정 이름, 프로젝트 설정 파일, 줄을 옮겨 올 템플릿(`<버전>/templates/project/config.sh`)을 알리고 멈춘다.
- 모델이나 effort 를 바꿨으면 프로젝트에서 `feature-skill exec native-agent-bridge.sh prepare-agents` 로 정의를 만들고 열려 있는 세션을 재시작한다. 건너뛰면 러너가 첫 모델 호출 전에 `NATIVE_AGENT_RESTART_REQUIRED` 로 멈춘다.
- 모델마다 지원하는 effort 가 다르므로 함께 맞춘다. 허용 여부는 각 CLI 가 검증한다.
- `feature-skill exec codex-app-server.sh preflight` 는 codex 호환성을 모델 호출 없이 확인한다. `TEST_CMD`, `LINT_CMD` 가 `CHANGE_ME` 여도 돈다.
- `CLAUDE_BACKEND`, `CODEX_BACKEND` 줄이 없으면 `native`, `app_server` 다. `claude -p` 나 `codex exec` 로 시작한 피처를 마치려면 `legacy_cli`, `legacy_exec` 를 명시한다.

로더는 `config.sh` 를 실행하기 전에 줄 단위로 검사한다. 런타임 함수 이름의 정의 줄이나 런타임 소유 이름(`PROJECT_ROOT`, `FEATURE_SKILL_DIR`, `VALIDATOR_CONTRACT_VERSION` 등 계약·포맷 버전 상수)의 대입이 있으면 줄 번호를 보여 주고 거부한다. Bash 파서가 아니므로 여러 줄 문자열 안이라도 줄 첫머리가 그 모양이면 걸린다. 그런 명령은 `env PROJECT_ROOT=…` 로 쓰거나 스크립트 파일로 옮긴다.

`config.sh` 는 0 으로 끝나야 한다. 문법 오류, `return N`, 마지막 명령의 실패로 0 이 아닌 값이 나오면 로드가 멈춘다. `[ -f F ] && source F` 로 끝내지 말고 `if [ -f F ]; then source F; fi` 로 쓴다. `set -e` 로 도는 호출자(러너, 루프)는 로더의 `[FAIL]` 없이 그 값으로 바로 끝난다.

### 훅

- **위임 파일.** 여섯 파일의 내용은 모두 같고 파일 이름이 훅 이름이다. 이벤트를 받으면 `feature-skill hook` 이 그 이벤트의 피처를 찾아 결속된 버전의 훅을 실행한다. 런타임을 업데이트해도 위임 파일과 훅 등록은 바뀌지 않는다. 피처와 관계없는 이벤트는 아무 출력 없이 지나간다. 공용 런타임이 없는 기기이거나, 기본 버전의 관리 명령이나 훅이 판정을 내지 못하고 실패하면 피처 Agent 호출(dispatch)을 거부한다. 그 밖의 이벤트에서는 그 실패를 그대로 돌려준다.
- **깨우기 훅의 timeout.** `feature_native_wake.sh` 는 `PostToolUse` 의 `Agent`·`SendMessage` 두 항목 모두 `"async": true`, `"asyncRewake": true`, `"timeout": 43200` 으로 등록한다. Claude Code 는 timeout 에 걸린 `asyncRewake` 훅을 출력 없이 끝내므로, timeout 이 요청의 대기 예산(기본 11220초) + 30초보다 짧으면 러너가 dispatch 전에 `NATIVE_CONTINUATION_UNAVAILABLE` 로 멈춘다. 종전 설치에서 옮긴 프로젝트의 `settings.json` 에 4200 이 남아 있으면 `init` 이 고칠 항목을 알린다. 두 항목의 `timeout` 을 43200 으로 바꾸고 Claude Code 세션을 다시 시작한다. 사용자 설정이나 `settings.local.json` 에 같은 훅이 또 있으면 그쪽도 바꾼다(가장 짧은 값이 적용된다).
  - 워커를 6시간까지 기다리려면 Claude Code 를 `FEATURE_NATIVE_WAIT_MAX_SEC=21600` 환경에서 시작하거나 러너 명령 앞에 붙인다. 예산 29220초로 배포 timeout 안에 든다.
  - native 요청을 기다리는 동안 훅 설정(`timeout`)을 바꾸는 것은 지원하지 않는다. Claude Code 는 훅을 시작할 때 등록된 timeout 으로 끝내지만, 훅은 시작한 뒤 설정 파일에서 timeout 을 다시 읽는다. 그 사이에 값을 늘리면 훅이 실제보다 긴 timeout 을 믿고 기다리다 출력 없이 끝날 수 있다. 바꾼 뒤에는 세션을 다시 시작하고 같은 `feature-run.sh` 명령을 실행한다.
- **conventions 주입.** `inject_conventions.sh` 는 세션의 첫 프롬프트에만 `conventions.md` 를 넣는다. 파이프라인이 띄운 자식 세션에는 넣지 않는다.
- **압축 복구.** `compact_recovery.sh` 는 `SessionStart` 에 `"matcher": "compact"` 로 등록한다. 세션에 결속된 피처가 있으면 피처 id, worktree, 상태, 대기 중인 요청, 다음 허용 행동을 알리고, 없으면 문서를 디스크에서 다시 읽으라는 지침을 낸다. 결속된 피처가 여럿이면 모두 나열하고 사용자에게 확인하게 한다. 기록을 쓰거나 승인을 만들지 않는다.
- **PreCompact.** `precompact.sh` 는 결속된 피처의 상태 줄을 압축 요약에 남기라는 지침만 낸다. 압축을 막지 않는다. 실제 요약에 반영되는지는 스모크로 증명되지 않으므로 `/compact` 뒤 첫 응답에서 확인한다.
- **Codex 가드.** `worker_guard.sh` 는 프로젝트 파일이다. 한 버전은 자기가 배포한 가드와 `CODEX_APP_GUARD_REVIEWED_SHA256` 에 등록된 지문만 받는다. 새 버전의 가드와 다르면 `init` 이 비교할 파일을 알린다. 상세는 [codex-app-server.md](../.claude/skills/feature/references/codex-app-server.md)에 있다.

## 업데이트

```bash
git -C <소스 저장소> pull        # update 는 네트워크에서 받지 않는다
feature-skill update             # 소스 저장소의 main 을 설치하고 기본 버전으로 바꾼다
```

한 번이면 준비된 모든 프로젝트의 **새 피처**가 새 버전을 쓴다. 프로젝트마다 할 일은 없다. 진행 중이거나 재개할 피처는 시작한 버전으로 계속되므로, 피처를 끝내거나 러너를 멈추고 업데이트할 필요가 없다.

- `ref` 로 브랜치, 태그, 커밋을 지정할 수 있다. 커밋된 내용만 설치한다.
- `--source <경로>` 는 다른 소스 저장소를 쓰고 그 경로를 기록한다.
- 이미 설치된 커밋이면 빌드하지 않고 기본 버전만 바꾼다.
- 스테이징에서 빌드, 조립, 검증, 설정 로드 확인까지 끝난 버전만 한 번의 이름 바꾸기로 들어온다. 어느 단계에서 실패하거나 끊겨도 기본 버전과 설치된 버전은 그대로다.
- `update` 와 `rollback` 은 동시에 하나만 돈다. 다른 쪽은 `FEATURE_SKILL_LOCK_WAIT_SEC`(기본 60초)까지 기다린 뒤 아무것도 바꾸지 않고 끝난다.
- 새 버전의 역할 템플릿이 달라졌으면 프로젝트의 첫 새 피처가 Agent 정의를 만들고 세션 재시작을 한 번 요청한다(`NATIVE_AGENT_RESTART_REQUIRED`).

`RUNTIME_REF_UNSUPPORTED` 는 공용 설치를 지원하지 않는 옛 커밋이라는 뜻이다. 이후의 커밋을 지정한다.

**런타임 형식이 바뀐 커밋.** 실행 파일의 ABI, 기능 세대, 목록은 각 버전이 스스로 판정한다. 이 값이 다른 버전끼리도 설치하고 되돌릴 수 있고, 진행 중인 피처는 시작한 버전으로 이어진다.

버전 폴더의 목록 파일(`release-manifest.json`)은 예외다. 설치된 명령은 자기가 아는 형식 번호만 읽으므로, 번호가 바뀐 커밋은 `update` 가 `RUNTIME_VERSION_INVALID: manifest` 로 거부한다. 새 명령도 옛 번호의 버전을 무효로 본다. 옛 버전에 결속된 피처를 모두 마친 뒤 새 체크아웃의 명령으로 설치한다.

```bash
bash <소스 저장소>/.claude/skills/feature/scripts/feature-skill.sh update
```

## 되돌리기

```bash
feature-skill rollback            # 직전 기본 버전으로
feature-skill rollback <version>  # status 에 나온 버전의 앞자리로
```

설치된 버전을 전체 검증한 뒤 기본 버전만 바꾼다. 빌드하지 않고, 프로젝트와 진행 중인 피처의 결속을 건드리지 않는다. 없는 버전, 여럿에 맞는 앞자리, 손상된 버전이면 아무것도 바꾸지 않는다.

## 피처의 버전 결속

첫 실행이 피처 worktree 의 `.agent-work/runtime.json` 에 버전을 적는다. 업데이트, 되돌리기, 재개, `--new`, 설정 변경은 이 기록을 바꾸지 않는다. 바꾸는 방법은 아래의 재결속뿐이다. finalize 하면 같은 기록이 archive 의 `manifest.json` 과 `finalize.json` 에 남는다.

새 버전을 쓰려면 새 피처 id 로 시작하거나, finalize 로 worktree 가 정리된 뒤 같은 id 로 다시 시작한다. 결속된 버전이 없거나 손상됐으면 다른 버전으로 대신하지 않고 멈춘다.

### 멈춘 피처의 재결속

런타임 결함으로 멈춘 피처는 고친 버전으로 옮겨 이어 갈 수 있다. 계약, 완료한 unit, 복구 기록, 사용량은 그대로 남는다. 공용 설치로 시작한 피처에만 쓸 수 있다.

1. 고친 버전을 설치한다. `feature-skill update` 를 실행하면 그 버전이 기본이 된다.
2. 원본 저장소에서 조회한다. 아무것도 바뀌지 않는다.

   ```bash
   feature-skill rebind --feature <id>
   ```

3. 출력에서 `compatibility=compatible` 이고 `hold=` 줄이 없는지 본다. `hold=` 가 있으면 그 줄의 안내대로 남은 작업을 먼저 끝낸다. `unsupported` 면 옮길 수 없으므로 원래 버전으로 계속한다.
4. 옮기기로 했으면 출력의 `rebind_id` 값(64자리) 한 줄을 원본의 `.claude/ALLOW_RUNTIME_REBIND` 파일에 적는다. 이 파일이 승인이고 한 번만 쓰인다. 그사이 피처의 기록이 바뀌면 효력이 없으니 다시 조회한다.
5. 적용한다. `[rebind] … 옮겼다` 가 나오면 끝난 것이다.

   ```bash
   feature-skill rebind --feature <id> --apply
   ```

6. `feature-skill run --feature <id>` 로 이어 간다.

도중에 끊기면 5의 명령을 다시 실행한다. 끝날 때까지 러너는 `RUNTIME_REBIND_INCOMPLETE` 로 시작하지 않는다. 자동으로 되돌리지 않는다. 옛 버전의 러너가 남아 있으면 pid 를 알리고 기다리므로, 그 러너가 끝난 뒤 다시 실행한다. 다른 피처, 기본 버전, archive 의 결속은 바뀌지 않는다.

옛 버전 디렉터리는 지우지 않는다. 남은 unit 의 워커 세션을 새로 시작할 때 옛 버전의 파일로 차이를 확인한다.

## 상태 확인

`feature-skill status` 는 기본 버전과 직전 버전, 설치된 버전의 검증 결과를 보여 준다. 저장소 안에서 실행하면 그 프로젝트의 배치(공용, 프로젝트 사본, 초기화되지 않음, 이관이 중단됨), 설정 파일, 빠진 필수 설정, 위임 파일과 훅 등록, Agent 정의, 피처마다 결속된 버전도 나온다. 쓰지 않는 Agent 정의도 보여 주며 지우지는 않는다.

종료 코드는 `0` 불일치 없음, `1` 오류, `2` 불일치 있음이다. `--json` 은 같은 내용을 JSON 으로 낸다.

## 종전 설치의 이관

예전 `install.sh` 는 스킬 전체를 프로젝트의 `.claude/skills/feature` 에 복사했다. 이 배치(프로젝트 사본)를 새로 만드는 명령은 이제 없다. 이관 전까지는 종전대로 동작한다. 공용 `/feature` 로 들어와도 사본이 있는 프로젝트는 그 사본을 쓴다.

```bash
cd <프로젝트>
feature-skill init --plan     # 옮길 파일, 만들 파일, 그대로 둘 파일을 먼저 본다
feature-skill init
```

1. **진행 중인 피처 확인.** 원본과 모든 worktree 에서 실행 중인 러너, 수용하지 않은 native 요청, 결과가 확정되지 않은 Codex 호출, finalize 하지 않은 피처, 끝나지 않은 실행을 찾는다. 하나라도 있거나 확인하지 못하면 `MIGRATION_HELD`(exit 2)로 미루고 아무것도 바꾸지 않는다.
2. **파일 분류.** 배포된 적이 있는 내용과 같은 파일은 관리 파일, 다르면 "고친 관리 파일"이다. `config.sh`, `specs/`, `*.local.md`, 모르는 파일은 사용자 파일이다. 고친 관리 파일이 있으면 목록을 내고 멈춘다. 이관하면 그 변경이 더는 적용되지 않는다. 옮겨도 되면 `--replace-modified` 를 붙인다.
3. **설정 비교.** `config.sh` 를 종전 위치와 새 위치에서 각각 평가해 값이 다르면 이름과 두 값을 보여 주고 멈춘다. 파일 위치에서 계산하는 값은 `$PROJECT_ROOT` 기준으로 바꾼다. 런타임 함수나 버전 상수가 든 아주 오래된 `config.sh` 는 실행하지 않고 거부한다. 표시된 줄(`# 헬퍼` 구분선 이하, 계약 버전 블록, `PROJECT_ROOT`, `FEATURE_SKILL_DIR`)을 지운 뒤 다시 실행한다.
4. **옮기기.** 원본과 모든 worktree 의 러너 잠금(`<WORK_DIR>/.runner.lock`)을 종전 러너와 같은 방식으로 잡고 1을 다시 확인한다. 잠금은 이관을 마치거나 되돌릴 때까지 쥐므로, 그동안 종전 설치의 러너는 시작하지 않는다. 그다음 관리 파일을 `.agent-work/archive/embedded-install/<시각>/` 으로 옮기고 새 파일을 놓는다. 지우는 파일은 없다. `config.sh` 는 `.claude/feature/config.sh` 로 그대로 복사한다.
5. **검사.** 설정 값, 위임 파일, 훅 위임, Agent 정의, 러너의 경로를 모델 호출 없이 확인하고, 이관 중에 새 worktree 가 생기지 않았는지 본다. 실패하면 종전 설치로 되돌린다.

종전 설치의 러너는 이관을 모른다. 이관이 잡는 러너 잠금은 같은 트리의 러너와 새 피처의 시작을 막지만, 잠금 직전에 시작 확인을 지난 새 피처는 막지 못하고 worktree 가 생긴 것을 보고 미루거나 되돌린다. 그래서 `feature-skill init` 으로 처음 이관하는 동안에는 그 프로젝트에서 러너와 피처를 진행하는 Claude Code 세션을 모두 멈춰 둔다. 중단된 이관을 되돌릴 때도 같다.

이관 뒤에 알아 둘 것:

- 읽는 설정은 `.claude/feature/config.sh` 하나다. 종전 `config.sh` 는 남아 있지만 읽지 않는다.
- 종전에 부르던 스크립트 경로(`.claude/skills/feature/scripts/feature-run.sh` 등)와 루트의 `feature-live` 는 공용 런타임으로 넘기는 작은 진입점으로 바뀐다. 있던 파일 자리에만 만든다.
- git 이 추적하던 파일의 이동과 추가는 작업 트리 변경으로 남는다. 확인한 뒤 직접 커밋한다.
- `settings.json`, `hooks.json`, `conventions.md`, 프로젝트가 소유하는 훅은 바꾸지 않는다.
- 열려 있는 Claude Code 세션을 다시 시작한다.

### 보류된 이관

`MIGRATION_HELD` 는 막는 피처마다 상태와 이어 가는 명령을 보여 준다. 종전 설치로 끝까지 마치고 finalize 하거나, 필요 없는 피처의 worktree 를 직접 지운(`git worktree remove <경로>`) 뒤 `feature-skill init` 을 다시 실행한다. 보류를 건너뛰는 옵션은 없다. 사본은 자기가 어느 버전인지 증명할 수 없어 종전 피처를 공용 버전에 결속하지 않는다. 보류된 동안에도 종전 설치로 새 피처까지 실행할 수 있다.

### 중단된 이관

이관 중에 프로세스가 끊기면 `status` 가 알리고, 피처 시작은 `MIGRATION_INTERRUPTED` 로 거부된다. `feature-skill init` 을 다시 실행하면 종전 설치로 되돌린 뒤 처음부터 다시 하거나, 검사까지 끝난 이관이면 마지막 단계를 마친다.

되돌릴 때는 이관이 놓은 파일을 저널에 적은 내용과 비교한다. 그사이 사용자가 고친 파일(예: 새 `.claude/feature/config.sh`)이나 이관이 만들지 않은 파일이 있으면 지우지 않고 멈추며 그 경로를 알린다. 그 파일을 다른 곳으로 옮긴 뒤 `feature-skill init` 을 다시 실행하면 이어서 되돌린다.

## 복구

| 코드 | 먼저 할 일 |
|---|---|
| `PROJECT_PATH_INVALID` | 프로젝트 안에서 실행했는지 본다. 설정이 없다고 하면 `feature-skill init` |
| `RUNTIME_VERSION_INVALID` | 손상된 버전을 옮기고 같은 커밋을 다시 설치한다(아래) |
| `RUNTIME_VERSION_MISSING` | 메시지에 나온 `update <커밋>` 으로 같은 버전을 다시 설치한 뒤 `rollback` |
| `RUNTIME_REF_UNSUPPORTED` | 공용 설치를 지원하는 이후의 커밋을 지정한다 |
| `RUNTIME_BINDING_INVALID`, `RUNTIME_BINDING_MISSING` | 지워지거나 바뀐 결속 기록을 원래 내용으로 되돌린다 |
| `RUNTIME_BINDING_MISMATCH` | 메시지에 나온 결속 버전의 명령이나 `feature-skill run` 으로 실행한다 |
| `RUNTIME_REBIND_INCOMPLETE` | 메시지에 나온 `rebind … --apply` 를 다시 실행한다 |
| `RUNTIME_REBIND_HELD`, `RUNTIME_REBIND_REFUSED` | 출력된 까닭을 해결하고 [재결속](#멈춘-피처의-재결속)을 다시 조회한다 |
| `MIGRATION_HELD` | 나열된 피처를 마치거나 worktree 를 지운다 |
| `MIGRATION_INTERRUPTED` | `feature-skill init` 을 다시 실행한다 |

모두 피처 상태를 쓰거나 모델을 부르기 전에 멈춘 것이다. 코드별 상세는 [exit-states-resume.md](../.claude/skills/feature/references/exit-states-resume.md)에 있다.

**손상된 버전의 재설치.** `feature-skill update <커밋>` 은 손상된 버전을 덮어쓰지 않고, 값을 채운 명령 두 개를 출력한다.

```bash
mv '<저장소>/versions/<id>' '<저장소>/versions/<id>.damaged'
FEATURE_SKILL_HOME='<저장소>' bash '<소스 저장소>/.claude/skills/feature/scripts/feature-skill.sh' update <커밋>
feature-skill rollback        # 그 버전이 원래 기본이 아니었으면 되돌린다
```

## 확인한 범위

- 무과금 스모크로 확인했다: 설치와 실패 처리, 업데이트와 되돌리기, 두 버전의 동시 실행과 재개, 훅 위임, 이관과 중단 복구. 가짜 모델과 임시 홈을 쓴다.
- 미확인이다: 실제 Claude Code 세션에서의 Agent 등록, 세션 재시작 뒤의 재개, 유휴 세션의 자동 깨우기, 위임 훅을 거친 실제 모델 호출. 실제 Codex 의 훅 신뢰와 실모델 호출도 공용 배치에서는 실행하지 않았다.
- 같은 커밋을 cargo 로 다시 빌드했을 때 실행 파일의 바이트가 같은지는 확인하지 않았다. 다르면 다시 설치한 버전이 기존 결속과 맞지 않아 `RUNTIME_VERSION_INVALID` 로 멈춘다.
- 재결속이 남은 옛 러너를 식별하는 것은 macOS 에서만 확인했다. 다른 운영체제에서는 미확인이다. 식별에 필요한 조회가 실패하면 러너가 남은 것으로 보고 진행하지 않는다.
- 빌드와 스모크는 macOS arm64(aarch64-apple-darwin)에서만 실행했다. macOS x86_64, Linux x86_64/aarch64(WSL 포함), Windows Git Bash 는 미검증이다. 다른 OS 나 아키텍처용 실행 파일은 검증에서 거부된다.
