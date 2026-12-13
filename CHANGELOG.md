# 변경 이력

주요 변경을 날짜별로 적는다. 세부 내용은 같은 날짜의 커밋을 본다.

## 2026-12-11

- 런타임을 프로젝트마다 복사하지 않고 사용자마다 한 번 설치한다(`~/.local/share/feature-skill`). 프로젝트에는 `.claude/feature/config.sh`, 훅 위임 파일, Agent 정의만 둔다.
- `feature-skill` 명령을 추가했다. `update` 한 번으로 준비된 모든 프로젝트의 새 피처가 새 버전을 쓰고, `rollback` 으로 되돌린다. `init` 은 프로젝트를 준비하고, `status` 는 상태를 보여 준다.
- 피처를 시작한 런타임 버전에 결속한다. 진행 중인 피처는 업데이트 뒤에도 같은 버전의 문서, 러너, 훅, 실행 파일을 쓴다.
- `install.sh` 는 공용 설치의 첫 실행용으로 바뀌었다. 스킬을 프로젝트에 복사하는 설치와 `--allow-inflight` 는 없어졌다.
- 종전 설치는 `feature-skill init` 이 옮긴다. 종전 설치로 시작한 피처가 남아 있으면 이관을 미루고, 실패하거나 끊기면 종전 설치로 되돌린다.
- 새 중단 코드를 추가했다: `PROJECT_PATH_INVALID`, `RUNTIME_VERSION_INVALID`, `RUNTIME_VERSION_MISSING`, `RUNTIME_REF_UNSUPPORTED`, `RUNTIME_BINDING_INVALID`, `RUNTIME_BINDING_MISSING`, `RUNTIME_BINDING_MISMATCH`, `MIGRATION_HELD`, `MIGRATION_INTERRUPTED`.
- native 워커를 오래 기다릴 때 깨우기 훅이 먼저 끝나 세션이 멈추던 문제를 고쳤다. 훅이 요청 기록의 대기 예산(워커 + 락 + 재개 결과 + 여유)을 읽고, 워커 대기 21600초(6시간)를 지원한다.
- **종전 설치에서 옮긴 프로젝트는 조치가 필요하다**: `settings.json` 에서 깨우기 훅 두 항목(`Agent`·`SendMessage`)의 `timeout` 을 4200 에서 43200 으로 바꾸고 Claude Code 세션을 다시 시작한다. 짧으면 러너가 native dispatch 전에 `NATIVE_CONTINUATION_UNAVAILABLE` 로 멈춘다. `feature-skill init` 이 고칠 항목을 출력한다. native 요청을 기다리는 동안 훅 `timeout` 을 바꾸는 것은 지원하지 않는다.
- 러너가 깨우기·알림 훅의 command 를 셸 해석대로 검사한다. 프로젝트 경로에 공백이 있는데 따옴표가 없으면 dispatch 전에 멈춘다(`docs/installation.md` 의 "깨우기 훅의 timeout").
- 예산을 넘기면 `WAKE_TIMEOUT` 과 함께 후속 대기 명령을 전달한다. 이미 dispatch 된 요청을 새로 감시할 때도 같은 명령을 안내한다.

## 2026-12-10

- `/feature-patch` 페이지에 patch 파일 다운로드 버튼을 추가했다.
- 구현 계약 형식을 올렸다. 파일 연산과 결정별 변경 경로를 필수로 적고, 파일 삭제나 unit 소유와 맞지 않는 계약은 모델을 부르기 전에 거부한다. 이미 구현 계약을 수용한 피처는 이전 형식으로 계속된다.
- 계약을 쓰는 반환마다 실제 검사와 역할 권한을 담은 `contract-plan.json` 을 만든다.
- 구현 계약 수용 직전에 프로젝트 명령을 실행하는 `CONTRACT_PREFLIGHT_CMD` 를 추가했다.
- 러너가 물은 질문의 답을 원장에 기록하는 `--record-decision` 을 추가했다.
- `--record-decision` 의 입력을 대기 이벤트 하나에 결속했다. 같은 계약으로 `--new` 를 시작해도 이전 입력은 거부되고, 구현 중 미결정의 답은 소스가 발생 시점과 같을 때만 기록된다.
- 계약 preflight 는 직전 통과를 다시 쓰지 않고 수용할 때마다 실행한다.
- finalize 의 병합 결과 검사가 스킬 런타임의 빌드 산출물을 피처 worktree 와 공유하지 않는다.

## 2026-12-09

- 부모 오케스트레이터의 사용량 관측과 `--cost-report` 를 추가했다.
- 새 유료 호출 직전에 피처·역할별 비용 예산을 검사한다.
- 컨텍스트 압축 뒤 진행 중인 피처의 상태를 복구하는 훅과 러너 출력 축약 훅을 추가했다.

## 2026-12-08

- 커밋 승인과 푸시 승인을 분리하고 승인 플래그를 프로젝트 저장소에 결속했다.
- 계약 도구와 Codex App Server 도구를 Rust 런타임으로 옮겼다. 파이프라인 실행에 Node.js 가 필요 없다.
- native Agent 결과가 준비되면 러너가 자동으로 재개된다.
- `/feature-patch` 를 추가했다.

## 2026-12-06

- 피처 계약을 TOON 초안과 canonical JSON 정본으로 전환했다. 구 Markdown 계약 피처는 이어서 실행할 수 없다.

## 2026-12-05

- 구현 리뷰의 `DEADLOCK`/`MAX_ROUNDS` 를 사용자 리뷰 결정으로 잇는 `--review-resolution` 을 추가했다.
- targeted test 와 최종 검증에 시간 한도를 추가했다.

## 2026-12-04

- `DONE` 이후의 변경을 다시 승인하는 `--reapprove` 를 추가했다.
- 같은 세션에 이미 전달한 참조 코드 블록을 생략한다.

## 2026-12-02

- native 워커 세션의 교체 판단에 `context_peak` 와 절대 상한을 추가했다. 상한 기본값은 400000 이다.

## 2026-12-01

- backend 설정이 없거나 비어 있을 때의 기본값을 `native`, `app_server` 로 바꿨다. 이전 기본값은 `legacy_cli`, `legacy_exec` 였다.
- 구현 중 발견한 `DOC_GAP` 에서 사용자가 승인한 파일만 unit 범위에 더하는 경로를 추가했다.
- 진행 중인 피처가 있으면 `install.sh` 가 활성 코드를 바꾸기 전에 멈춘다.

## 2026-11-30

- Codex 최종 메시지가 공백만 이어지면 turn 을 중단한다.

## 2026-11-27

- 런타임을 `config.sh` 에서 `scripts/lib/` 로 분리했다. 이전 설치는 [구 설치 이관](docs/installation.md#종전-설치의-이관) 절차가 필요하다.

## 2026-11-25

- Codex 역할을 `codex app-server` 로 실행하고 이를 기본 backend 로 정했다.

## 2026-11-23

- Claude 역할을 메인 세션의 native Agent 로 실행하고 이를 기본 backend 로 정했다.

## 2026-11-20

- Unit 정적 검사, 위험도별 추가 검증, `DONE` 사후 분석 보고서, `--contract-impact` 를 추가했다.

## 2026-11-18

- 리뷰 전 프로젝트 빠른 검사를 추가했다.

## 2026-11-15

- `SKILL.md` 를 진입 문서로 줄이고 상세 절차를 `references/` 로 분리했다.

## 2026-11-09

- 합의 에스컬레이션에 사용자가 답하면 검증자를 다시 부르지 않고 다음 단계로 진행한다.

## 2026-10-27

- 피처 하나를 워커 세션 하나가 이어서 구현한다.

## 2026-10-25

- ntfy 완료 알림을 추가했다.

## 2026-09-16

- 승인된 결과를 원본 작업 트리에 커밋 없이 반영하는 `--finalize` 를 추가했다.

## 2026-09-12

- 구현을 기능 단위로 나눠 직렬 실행한다.

## 2026-09-09

- 피처별 전용 worktree 와 모델 ID 기반 CLI 라우팅을 추가했다.

## 2026-08-26

- 결정론적 제어를 `feature-run.sh` 러너로 분리했다.

## 2026-08-07

- `install.sh` 를 추가했다.

## 2026-08-06

- 첫 버전.
