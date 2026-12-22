# GOAL — Feature Skill 미해결 과제 정리와 역할별 Codex 서비스 등급 지원

`DEV-asdf-516/feature-skill`의 남은 TODO 3건을 처리하고, 공용 `pitfalls.md`에서 반복되는 실패를 줄인다. Codex App Server를 쓰는 역할은 서로 독립적으로 서비스 등급을 선택할 수 있게 한다.

기준은 2026-12-21 [main 26eddd8](https://github.com/DEV-asdf-516/feature-skill/commit/26eddd82497d1b232c6595c92cdce788d9f0440f)이다. 아래 `scripts/`와 `references/`는 `.claude/skills/feature/` 기준이다. 구현을 시작할 때 실제 HEAD와 비교해 이미 고친 항목은 회귀 검증으로 닫고 이후 추가된 기록은 보존한다.

## 1. 완료해야 할 일

| ID | 대상 | 완료를 판단할 관찰 결과 |
|---|---|---|
| T1 | 버린 native 워커 요청 | 근거가 확실한 시도는 사슬 복구 계획에 들어간다. 불확실하면 어느 unit에서 왜 막혔는지 보인다. |
| T2 | macOS 동시 사용 | 전체 스모크 도중 실제 Watch와 Claude Code가 등록부를 정상 변경해도 오탐과 등록 유실이 없다. |
| T3 | macOS 질문 알림 | 새 질문마다 피처 이름이 담긴 시스템 알림이 한 번 뜬다. 답변·종료 후 중복 알림은 없다. |
| P1 | 공용 함정 10절 125항목 | 현재도 발생하는 결함을 고치고, 이미 예방되는 문제와 사람이 판단할 절차를 구분해 정리한다. |
| P2 | 연결된 worktree의 패치 | finalize 후에도 원본 worktree에서 해당 피처의 정확한 보관본을 찾아 패치를 만든다. |
| C1 | 역할별 서비스 등급 | 워커만 `fast`이면 워커의 `turn/start`에만 `serviceTier: "priority"`가 실린다. 세션과 이전 결과도 같은 등급일 때만 이어 쓴다. |

이 목표 문서를 요구의 고정 출처로 사용한다. `docs/TODO.md`와 `references/pitfalls.md`는 이번 피처가 수정하므로 같은 계약의 `SPEC_DOCUMENT` 출처에서 분리한다.

## 2. T1 — 버린 native 워커 요청과 미확정 실행 구분

### 재현 조건

예를 들어 01~04를 완료하고 05의 native 워커 요청을 호출 전 트리와 동일한 상태에서 `discard`한다. 05에는 `before.tree`와 `worker-before.tree`가 남고 `worker-after.tree`는 없다. 이후 02의 계약이 바뀌면 03·04의 완료 기록이 남은 상태에서 `UNIT_CHECKPOINT_CHAIN_STALE`이 발생한다.

기준 코드의 `native-agent-bridge.sh`는 요청을 `ABANDONED`로 바꾸고 pending 포인터를 `native-agent/abandoned/<request_id>.pending.json`으로 옮긴다. `scripts/lib/contract/chain-recovery.sh`의 `chain_recovery_wip_evidence`는 after 파일이 없으면 실패한다. 격리 재현에서 이 함수는 해시를 출력하면서 종료 코드 1을 반환했다. 출력 존재만으로 성공을 판단하지 않는다. `scripts/feature-run.sh`는 이 실패와 복구할 사슬이 없는 경우를 같은 `NO_CANDIDATE`로 내보낸다.

### 요구사항

1. 실제 discard 기록에서 **이번에 버린 시도**를 식별한다. 보관 포인터와 원 요청의 ID·경로, 피처·worktree, native WORKER, unit·호출 지점(slot과 태그), 요청 상태와 호출 전 트리를 대조한다. `pre_tree`, `pre_state.before_tree`, 해당 시도의 `worker-before.tree`와 unit 기준선의 관계를 확인한다. 같은 unit에서 과거에 버린 요청 하나만 찾아 새 미확정 시도를 통과시키지 않는다.
2. 해당 시도에서 남긴 변경이나 미결 요청이 없고 동일 시도임이 입증될 때만 기존 복구 계획에 포함한다. 버린 요청은 완료·PASS·테스트만 재개할 근거가 아니다. 이전 형식의 기록도 증거가 충분하면 처리한다. 근거가 부족하면 추측하지 않는다.
3. 조회·승인·활성화·중단 후 재개가 같은 증거를 검사한다. 계획 지문에 판정을 좌우하는 증거를 포함하고 사용 직전에 재검사한다. `scripts/unit-run.sh`의 `WORKER_OUTCOME_UNCERTAIN`과 복구 중 기존 시도 보관 경로까지 확인한다. 계획만 나오고 승인 직후 같은 이유로 멈추면 미완료다.
4. 새 계약 후보가 없다는 기존 `verdict` 의미를 지킨다. `--contract-impact --json`은 복구 가능하면 `chain_recovery.plan_id`와 `plan`을, 판정이 막히면 해당 unit·시도·사유와 확인할 근거를 구조화해 제공한다. 일반 출력에서도 원인을 알 수 있어야 한다. 정상적으로 복구 대상이 없는 경우와 구분한다.
5. 조회는 모델 호출·승인 소비·원장 변경 없이 끝난다. 기존 사슬 복구 승인과 재검증 의무를 유지한다. 요청이나 after 파일을 꾸며내거나 코드·index를 원복하지 않는다. 승인 후 새로 처리하는 unit은 기존 절차로 진행하고, 보존 대상의 코드와 완료 기록은 그대로 둔다.

**AC-01** 격리된 가짜 native 실행에서 실제 discard 절차를 거쳐 위 상태를 만든다. 조회를 두 번 해 같은 계획을 받고 승인한 뒤, 중단과 재개를 거쳐 해당 unit이 진행되는지 확인한다. 워커 호출 수, 보존한 파일·index·완료 기록, 재검증 결과를 비교한다.

**AC-02** 근거 없는 before 단독, 다른 unit·태그·트리, 같은 slot의 오래된 discard 뒤 새 중단, 살아 있는 pending, 잔여 변경, 잘못된 포인터, 계획 후 증거 변경을 각각 거부한다. 미확정 `test-fix`도 계속 막는다. 거부 시 신규 호출과 기존 결과 재사용은 0회다. 정상 완료·진행 중인 복구·복구 대상 없음의 기존 판정도 검증한다.

## 3. P1·P2 — 공용 함정 정리와 재발 방지

### P1. 전체 항목 대조

`references/pitfalls.md`의 원래 절과 항목 순서로 추적한다. 각 항목을 현재 코드·테스트·정본 문서와 대조하고, **결함 수정 / 기존 방어 확인 / 절차 유지 / 중복·구식 안내 정리** 중 주 판정 하나를 기록한다. 같은 원인은 한 번만 수정한다. 아래는 기준본의 분모와 확인할 내용이다.

| 원래 절 | 항목 수 | 확인할 내용 |
|---|---:|---|
| §1 훅과 1회용 플래그 | 19 | 승인 소모 시점, 저장소 결속, 계약 변경·gap 승인과 이력 보존 |
| §2 설정과 설치 | 21 | 누락된 선택 설정, 버전 결속, 사용자 설정 보존, CLI 선택, native 정의 등록 |
| §3 스킬 문서 크기 | 4 | 진입 문서와 참조 문서 한도, 중립 예제, 절 번호를 인용하는 링크 |
| §4 계약·지문·체크포인트 | 20 | 기준선에 없는 근거 파일, 요청 출처와 수정 경로 중복, gap 범위 확장과 완료 unit 재실행 |
| §5 러너 사본과 셀프 호스팅 | 8 | 실행 사본의 Rust 준비, 프로젝트 루트와 검사 환경 분리, native 수리 명령의 대상 |
| §6 스모크와 회귀 | 15 | 가짜 CLI 고정, 설정·알림·HOME 격리, 실제 종료 코드, 실행 중인 버전의 저장 위치 |
| §7 백그라운드 작업과 알림 | 8 | 종료 증거, 멈춤과 완료 구분, native 인계·재개 절차 |
| §8 산출물 전달 | 4 | linked worktree의 archive 탐색, 정확한 패치 출처, 실제 index 보존 |
| §9 구현 문서와 워커 환경 | 21 | 변경 파급, 검사 대상·인자·부산물, 결과 내용 단언, 부하에 따른 가짜 서버 응답 순서 |
| §10 finalize와 동시 피처 | 5 | 승인된 트리와 실측 대상, 동시 실행의 영향, 잘못 분류된 Advisor 사용량 안내 |
| **합계** | **125** | **누락·중복 판정 0건** |

- 현재 코드에서 재현되는 하네스 결함은 최소 재현을 만들고 수정한 뒤 재발을 잡는 검사를 남긴다. 기존 검사로 이미 방어하면 그 근거를 재사용한다. 프로젝트별 관례, 권한 결정, 사용자 승인은 사람이 판단할 절차로 유지한다.
- 특히 §4의 ignored 파일을 `evidence.path`로 인용하는 경우와 `SPEC_DOCUMENT`를 같은 피처의 수정 대상으로 삼는 경우를 재현한다. 뒤늦게 워커 진입이나 결과 수용이 깨진다면 기존 계약 작성·사전 검사에서 대상 경로, 영향과 대안을 먼저 알려 준다. 기준선에서 읽을 수 있는 정상 근거와 변경하지 않는 출처는 그대로 통과해야 한다.
- §4의 DOC_GAP·범위 확장·재합의·사슬 복구 안내는 현재 지원 명령과 실제 재실행 범위를 대조한다. 정상 복구 명령이 처리하는 상황에 남은 수동 파일 이동·복원 안내를 정리한다. 승인이나 불확실한 결과의 차단 조건을 완화하지 않는다.
- 해결된 임시 대처법은 걷어 내고 중복 절차는 정본을 연결한다. 남은 함정은 한 항목에 조건과 행동을 짧게 쓴다. §10의 Advisor 안내는 사용량 문서와 맞춘다. 기존 §1·§7 등 인용 위치를 함께 점검한다. 로컬 전용 `pitfalls.local.md`의 프로젝트 정보는 공용 문서나 fixture에 넣지 않는다.

**AC-03** 기준 125항목의 판정과 근거를 검증 보고에 남긴다. 같은 근거는 범위로 묶어도 된다. 각 판정 합계와 누락·중복을 확인하고 새로 발견한 미해결 건은 사유와 재현 조건을 남긴다. 공용 함정 문서 자체에 감사 이력을 누적하지 않는다.

### P2. 연결된 원본 worktree의 finalize 보관본

기준본에서 연결된 원본의 `$WORK_DIR/archive/worktree/<id>/…/finalize.json`을 직접 조회하면 발견되지만, 같은 위치에서 `feature-patch.sh --list`는 누락하고 `--feature <id>`는 메인 체크아웃만 찾아 종료 코드 1을 낸다.

- `scripts/feature-patch.sh`, `scripts/feature-worktree.sh`, `scripts/lib/manage/select.sh`의 원본 선택을 맞춘다. `entry --skill feature-patch`, `exec`, 직접 실행, 목록과 실제 생성이 같은 피처·보관본·결속 버전을 사용해야 한다.
- 살아 있는 피처 worktree의 기존 우선순위와 일반 메인 체크아웃 동작을 보존한다. finalize 후에는 해당 원본의 최신 유효 기록을 사용한다. 다른 원본의 동명 피처나 손상된 기록을 임의로 대체하지 않는다. 출처를 확정할 수 없으면 원인을 알린다.

**AC-04** 메인과 linked 원본, finalize 전후, 동명 ID, 여러 보관 시점, 누락·손상·결속 불일치를 검증한다. 보관본의 `feature.patch`와 결과 `patch.txt`가 바이트 단위로 같고 `meta.json`의 출처·트리·해시가 맞아야 한다. 원본과 피처의 추적 파일·index는 바뀌지 않는다.

## 4. C1 — 역할별 Codex App Server 서비스 등급

### 설정과 전송

다음은 워커가 Codex로 라우팅되는 프로젝트의 예시다. 워커의 기본 모델이나 다른 역할의 모델·effort를 변경하지 않는다.

```bash
CODEX_BACKEND="app_server"
DESIGNER_SERVICE_TIER=""
VALIDATOR_SERVICE_TIER=""
WORKER_SERVICE_TIER="fast"
REVIEWER_SERVICE_TIER=""
FIXER_SERVICE_TIER=""
```

- 소스 템플릿은 `.claude/skills/feature/config.sh`다. `scripts/lib/release.sh`가 배포할 때 `templates/project/config.sh`로 옮긴다. 소스 템플릿과 `scripts/lib/config-defaults.sh`에 다섯 설정을 선택값으로 추가하고 배포본과 신규 `init` 결과도 확인한다. 기존 로더의 환경 변수·프로젝트 설정·기본값 우선순위를 유지한다. 기존 사용자 설정을 덮어쓰지 않는다. 설정 줄이 없는 프로젝트에서도 `set -u` 오류 없이 동작해야 한다.
- `scripts/lib/backend/router.sh`에 `role_service_tier`를 두고 실제 backend가 `codex_app_server`인 역할의 값만 읽는다. DESIGNER도 변수명은 `DESIGNER_SERVICE_TIER`다. Claude native·legacy CLI와 Codex `legacy_exec`의 인자, 원장 판정, 실행 선택은 그대로 둔다.
- 설치된 codex-cli 0.172.0에서 생성한 스키마의 `TurnStartParams`, `ThreadStartParams`, `ThreadResumeParams`는 선택 필드 `serviceTier`를 허용한다. 격리된 로컬 실측에서 `-c service_tier="fast"`는 `config/read`에 `fast`, `thread/start` 응답에 `priority`로 나타났다. `priority`를 직접 주면 양쪽 모두 `priority`였다. 실제 모델 turn은 보내지 않은 확인이다.
- `fast`와 `priority`의 유효값을 `priority`로 통일한다. 그 외 등급의 별칭을 추측하지 않는다. **미설정은 기존 Codex 설정을 그대로 두는 뜻**이다. `-c service_tier` 인자와 RPC의 `serviceTier` 키를 모두 생략한다. 빈 문자열이나 JSON `null`도 보내지 않는다.

### 구현 경로와 일치 검사

| 위치 | 필요한 동작 |
|---|---|
| `scripts/codex-app-server.sh` | 호출 JSON의 `service_tier`에 역할이 요청한 유효값을 기록한다. 기존 `status`에서 요청 등급과 서버 응답을 구분할 수 있게 한다. preflight 필수 스키마 목록에 `v2/TurnStartParams.json:serviceTier`를 추가하고 이전 캐시로 새 검사를 건너뛰지 않게 한다. 등급을 사용할 수 없으면 turn 전송 전에 누락 필드를 알린다. |
| `rust/crates/feature-codex-app-server/src/run.rs` | `server_args`의 `-c service_tier="…"`와 실제 `turn/start.params.serviceTier`에 같은 유효값을 전달한다. 새 thread와 resume 모두 적용한다. 전송 로그에도 실제 필드의 유무와 값이 일치해야 한다. |
| 유효 설정 확인 | `thread/start`·`thread/resume` 응답을 `settings_echo`에 반영한다. 명시한 등급과 서버가 돌려준 유효 등급이 다르면 `CODEX_APP_SERVER_SETTINGS_MISMATCH`로 turn 전에 중단한다. 미설정 역할에 Codex 자체 기본값이 보이는 것은 충돌이 아니다. |
| 세션과 재사용 | App Server 세션 원장의 저장·재개 검사, `scripts/worker-session.sh`의 워커 저널, `codex_app_result_reusable`의 두 경로(현재 key와 같은 역할·label의 다른 key)에 등급을 포함한다. 모델·effort·계약·schema·thread 등 기존 조건을 유지한다. |
| 문서와 fixture | `references/pipeline-contracts.md`, 필요 시 `references/codex-app-server.md`에 설정·별칭·미전송·불일치 복구를 설명한다. 가짜 서버의 스키마·응답·요청 수집과 설정 격리를 맞춘다. |

이전 기록에 필드가 없으면 미설정으로만 해석한다. 미설정과 명시적 등급 사이의 변경도 등급 변경이다. 도중 변경은 기존 `SESSION_LEDGER_MISMATCH` 또는 `WORKER_SESSION_MISMATCH`로 알리고 자동 재개·새 세션·재전송을 하지 않는다. 원장 확정 전에 다른 등급의 읽기 전용 `RESULT_READY`가 남으면 기존 `CODEX_TURN_RESULT_UNCONSUMED`로 보존한다. `fast`와 `priority`의 표기 차이만으로 거부하지 않는다.

### 무과금 회귀

가짜 서버가 **실제로 받은 argv와 JSON-RPC**를 검사한다. 로그 문자열만 검사하거나 JSON 키 부재와 `null`을 같은 것으로 비교하지 않는다. 가짜 모델 라우팅을 명시해 워커가 실제로 App Server 경로를 지나게 한다.

| ID | 입력 | 기대 결과 |
|---|---|---|
| AC-05 | 다섯 역할 모두 Codex, 워커만 `fast` | 워커의 신규·재개 turn에만 `priority`가 실린다. 리뷰어·검증자·디자이너·수정자는 인자와 키가 모두 없다. |
| AC-06 | 다섯 역할을 한 번씩 단독 설정, 전부 빈 값, 설정 줄 없는 구버전, Claude·legacy 혼합 | 선택한 App Server 역할만 적용된다. 빈 값은 기존 인자·RPC·재개·재사용 동작과 같다. 다른 역할과 다음 호출에 값이 새지 않는다. |
| AC-07 | 같은 값, 별칭만 변경, 미설정 ↔ 명시, 다른 등급, 옛 원장, 같은 key·다른 key의 완료 결과 | 유효값이 같을 때만 기존 조건에 따라 재개·재사용한다. 불일치 시 이전 결과 소비와 자동 전송은 0회다. |
| AC-08 | 등급 지정 시 스키마 필드 누락, 구 preflight 캐시로 누락 은폐 시도, 신규·재개 응답 등급 불일치 | 원인을 구분해 중단한다. `turn/start` 0회, legacy 대체 0회다. 등급 미지정 시 기존 모델·effort와 JS/Rust 호환 검사가 유지된다. |

## 5. T2·T3 — macOS에서 실제 사용 확인

자동 검사 결과와 실제 화면 관찰을 따로 기록한다. 설치본이 어떤 버전인지, 질문 훅과 알림 권한이 유효한지 확인한다. 시험 프로젝트를 사용하고 기존 사용자의 등록과 설정은 보존한다.

**AC-09 · T2** 최종 전체 스모크가 실행 중인 시간에 설치된 Feature Watch에서 시험 프로젝트 A를 추가·연결 해제한다. 별도 시험 프로젝트 B에서는 Claude Code로 러너 또는 `feature-skill init`을 실행한다. 작업 시각이 스모크 실행 구간과 겹치는지, A·B 등록 상태가 의도대로 남는지, 정상 등록부 변경 때문에 스모크가 실패하지 않는지 확인한다. 스모크 자체의 보호 위치 쓰기를 잡는 기존 음성 검사도 통과해야 한다.

**AC-10 · T3** 실제 Claude Code와 설치된 Watch를 연결해 아래를 macOS 시스템 팝업에서 확인한다. 질문·답변 원문을 증거에 남기지 않는다.

| 관찰 상황 | 기대하는 새 팝업 |
|---|---|
| 질문이 없는 `NEED_DOCS` | 0회 |
| `NEED_DOCS`에서 새 질문, 다른 진행 상태에서 새 질문 | 각각 피처 이름을 포함해 1회 |
| 상태를 바꾸지 않고 서로 다른 질문 두 개를 순서대로 발행 | 질문마다 1회, 총 2회 |
| 같은 질문 재조회, 이미 답한 질문 재조회, 종료한 피처 재조회 | 추가 0회 |

실패하면 훅 기록, 피처 연결, Watch 판정, OS 표시 단계 중 어디서 끊겼는지 좁힌다. 제품 결함이면 회귀를 추가하고 수정 후 재확인한다. 환경·권한 때문에 실제 확인이 불가능하면 해당 항목만 미확인으로 남기고 확인한 범위와 남은 조건을 기록한다. 가짜 이벤트나 단위 테스트만으로 실기 항목을 닫지 않는다.

## 6. 실행 순서와 인수 증거

1. 기준본에서 재현하고 영향받는 기존 검사와 문서를 먼저 찾는다. 셀프 호스팅은 격리된 러너 사본을 사용한다. 실제 진행 중인 피처 기록과 설치된 런타임을 수정하지 않는다.
2. 복구, 패치 탐색, 서비스 등급, 함정 정리를 독립적으로 검증한다. 설정 추가는 `config_fixture_set` 등으로 테스트 사본에도 반영한다. 새 검사는 스모크 실행기의 선택 대상인지 확인한다.
3. 변경 부분의 검사가 끝나면 최종 트리에서 전체 무과금 스모크를 실행한다. 이 실행과 T2를 겹쳐 진행한다. 모델 전송 검증은 가짜 서버로 하고 실제 유료 회귀는 별도 승인 없이 실행하지 않는다.

```bash
bash tests/run-smokes.sh smoke-contract-change smoke-native-bridge smoke-implementation-units
bash tests/run-smokes.sh smoke-feature-patch smoke-feature-binding smoke-feature-worktree
bash tests/run-smokes.sh smoke-config-fixture smoke-shared-layout smoke-codex-app-server smoke-app-server-parity
bash tests/run-smokes.sh --full
```

**AC-11** 기준·결과 커밋 또는 트리, 재현 전후 차이, AC별 증거, 실행한 명령·종료 코드, 전체 스모크의 계획 대비 실행·누락·실패 수와 macOS 관찰 결과를 보고한다. `plan.json`, `run.json`, `summary.txt`로 확인하고 시간 초과나 판정 불가를 통과로 세지 않는다.

**AC-12** `docs/TODO.md`의 규칙대로 증거가 갖춰진 절만 제거한다. T1은 승인 후 실제 재개까지, T2·T3는 각 실기 결과까지 있어야 닫는다. 미완료 항목은 남은 작업과 원인을 구체적으로 갱신한다. 검증 뒤 문서를 바꿨다면 최종 변경분도 검사하고 증거가 가리키는 트리를 명시한다. 최종 보고에서 해결한 결함, 계속 필요한 운영 절차, 아직 확인하지 못한 항목을 구분한다.
