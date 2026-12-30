# 테스트

## 스모크 실행기

`tests/run-smokes.sh` 가 무과금 스모크를 고르고, 같은 동시 실행 예산(`-j N`, 기본은 코어 수와 8 중 작은 값)으로 돌린다. 유료 회귀(`*-regression.sh`)는 어떤 프로파일도 고르지 않는다.

`tests/run-smokes/`의 `affected.sh`는 변경 영향, `plan.sh`는 선택할 작업, `order.sh`는 배정 순서, `job.sh`는 단일 작업의 실행 한도, `report.sh`는 결과 집계를 맡는다. 임시 프로젝트에 실행기를 복사할 때는 `runner-copy-fixture.sh`의 `copy_smoke_runner`를 사용한다.

계약 작성 검사에서는 `contract-authoring-fixture.sh`가 기본 프로젝트를 준비하고, `contract-authoring-v2-fixture.sh`가 버전 경계 검사용 두 번째 프로젝트를 준비한다. 범위 확장 검사의 여섯 묶음은 `doc-gap-scope-fixture.sh`의 세 unit 프로젝트를 사용한다.

| 명령 | 고르는 것 | Rust 단계 |
|---|---|---|
| `bash tests/run-smokes.sh` 또는 `--full` | 무과금 스모크 전부(`tests/smoke-*.sh`, `install-smoke.sh`, `validator-fixture-smoke.py`) | fmt·clippy·test·release 빌드·스테이징 |
| `--release` | 전체 + 추적하는 `*.sh` 전부의 `bash -n` | 전체와 같다 |
| `--quick` | 빠른 핵심 사례 15개(아래 목록) | release 빌드·스테이징만 |
| `--affected [--base <ref>]` | 기준점 이후 바뀐 파일이 닿는 사례. 정할 수 없으면 이유를 적고 전체로 바꾼다 | `rust/` 가 바뀌었으면 넷 다, 아니면 release 빌드만 |
| `--compatibility` | 기준 JS 와 Rust 의 차등 시험, legacy 전송, JS 시절 기록의 재개, node 없는 실행 | release 빌드만 |
| `<이름 패턴>...` | 경로에 패턴이 들어간 파일의 합집합. 사례로 나뉜 파일은 묶음 전부 | release 빌드만 |
| `<패턴>:<사례>` | 그 사례가 든 묶음만(앞 사례와 묶인 준비·시나리오 포함) | release 빌드만 |
| `--strict-selectors <파일>[:<사례>]...` | 정확한 이름이 가리키는 파일·묶음만. 계약의 targeted test 와 재현 명령에 쓴다 | release 빌드만 |

- `--plan` 을 붙이면 실행하지 않고 요청 프로파일과 실제 프로파일, 영향 분석의 기준점과 사유, Rust 단계, 작업 목록만 출력한다.
- `--plan --json` 은 같은 계획을 stdout 에 JSON 하나로 낸다: `{version, requested_profile, profile, strict, jobs:[{id, file, cases}], errors:[{code, selector, message, candidates}]}`. 종료 코드는 실제 실행과 같다. 옵션 오류와 엄격한 선택자의 오류는 `jobs` 를 비우고 `errors` 에 담는다. 그 밖의 실패(엄격하지 않은 사례 선택 실패, 고른 작업 0건, 선언을 읽지 못함)는 JSON 없이 stderr 와 종료 코드로만 알린다.
- 프로파일과 패턴은 함께 쓰지 않는다. 잘못된 옵션·`-j`·한도는 아무것도 실행하지 않고 125 로 끝난다. 고른 작업이 0건이면 통과로 치지 않고 1 로 끝난다.
- 선택 실행(패턴·quick·affected·compatibility)은 시작 줄에 "선택 실행" 을 적는다. 최종 확인은 인자 없이 돌린다.
- 중첩 실행(스모크 안에서 부른 실행기)은 바깥 실행이 스테이징한 런타임을 물려받아 빌드하지 않는다.

### 정확한 선택(`--strict-selectors`)

패턴은 이름의 일부만 맞아도 고른다. `smoke-contract-change` 는 `smoke-contract-change-txn.sh` 도 고르므로 `smoke-contract-change:safety` 는 txn 파일에 없는 사례를 찾다가 멈춘다. 사람이 손으로 돌릴 때는 편하지만 계약에 적는 명령에는 맞지 않는다.

- 선택자는 저장소 경로(`tests/smoke-contract-change.sh`)나 파일 이름 전체(`smoke-contract-change.sh`)다. 사례는 `tests/smoke-contract-change.sh:safety` 처럼 `.sh` 까지 쓴 뒤에 붙인다.
- 하나라도 틀리면 125 로 끝나고 빌드와 스모크를 시작하지 않는다. 틀린 선택자를 모두 모아 원인과 쓸 수 있는 정확한 표기를 보인다. 원인은 `INVALID`(형식 오류) · `NO_MATCH`(없는 이름) · `NOT_EXACT`(부분 이름) · `CASE_NOT_FOUND` · `CASE_NOT_SPLIT`(사례로 나뉘지 않은 파일) · `EMPTY_CASE` · `DUPLICATE_CASE`(묶음 선언 중복) · `NO_SELECTORS` · `OPTION_INVALID` 다.
- 같은 묶음을 여러 번 고르면 한 번만 돈다. 옵션을 붙이지 않은 실행의 선택과 종료 코드는 그대로다.

### 이 저장소를 /feature 로 고칠 때

`.claude/feature/config.sh` 가 이 저장소의 프로젝트 설정이다. 배포되는 템플릿(`.claude/skills/feature/config.sh`)을 읽은 뒤 이 저장소의 `TEST_CMD`·`LINT_CMD`·`CONTRACT_PREFLIGHT_CMD` 를 덮는다. 로더는 스킬이 이 저장소 안에서 돌 때만 이 파일을 쓴다.

이 저장소의 피처 러너는 `bash tests/run-smokes.sh --fail-fast`로 전체 검사를 시작한다. 첫 작업이 실패하면 이미 실행한 작업을 끝까지 기다리고 대기 작업만 `SKIP`으로 기록한다. 실행한 작업에서 시간 초과나 결과 불명이 확인되면 기존의 종료 코드 우선순위를 적용한다. `jobs.txt`와 `summary.txt`에는 미실행을 구분하고 `run.json`의 `skipped`에 미실행 작업 ID를 남긴다. 생략된 작업은 CPU·실행시간 산정과 시간 이력 갱신에서 제외한다. 수정 뒤에는 전체 계획부터 다시 실행한다. 여러 실패를 한 번에 조사할 때는 옵션 없이 `bash tests/run-smokes.sh`를 쓴다. 일반 실행과 CI의 기본 동작은 유지된다.

`CONTRACT_PREFLIGHT_CMD` 는 `tests/contract-preflight.sh` 다. unit 의 `targeted_test` 가 `tests/run-smokes.sh` 를 직접 부르면 `--plan --json` 으로 선택을 확인하고, 틀렸거나 `--strict-selectors` 가 없으면 계약을 수용하지 않는다. 빌드·스모크·모델은 부르지 않는다. unit 이 만들 파일에 달린 선택은 `UNKNOWN` 으로 두었다가 그 unit 이 시작될 때 다시 확인한다. 현재 계획이 유효해도 앞 unit 이 선택된 파일이나 실행기를 변경하면 `SMOKE_PLAN_MAY_CHANGE`로 같은 재확인을 예약한다. 그 밖의 PASS는 반복 확인하지 않으며, 명시적 선택자의 strict 필수 여부는 미래 파일 판정과 독립적으로 검사한다.

```bash
bash tests/run-smokes.sh --strict-selectors --plan tests/smoke-contract-change.sh:safety   # 계약에 적기 전에 확인
```

`--quick` 목록: runtime-loader, runtime-artifact, node-free, bash-guard, tool-output, parent-usage, feature-contract, feature-patch, validator-fixture-smoke, native-background-capture, worker-guard, delivery-record, delivery-report, delivery-compare, runner-watch. 기준은 부하가 큰 전체 실행(2026-12-15 기준선)에서도 30초 안쪽이었던 파일이면서 로더·런타임 검증·계약 codec·훅·전사 해석·전달 기록·가드를 하나씩 덮는 것이다. 목록은 `tests/run-smokes.sh` 의 `QUICK_SET` 에 있고, 없는 파일을 적으면 계획 단계에서 125 로 멈춘다. 러너 전 구간을 도는 종단 사례는 한 묶음이 30초를 넘어 넣지 않았다 — 종단 확인은 `--affected` 나 패턴으로 한다.

### --affected 의 규칙

- 기준점: `--base <ref>` 를 주면 그 ref 가 가리키는 커밋 자체다(공통 조상으로 바꾸지 않으므로 그 커밋에만 있는 변경도 차이로 잡힌다). `--base`를 생략하면 `refs/remotes/origin/HEAD`와 HEAD의 공통 조상을 쓴다. 원격 HEAD가 직접 커밋을 가리켜도 그 값을 쓰고, 원격 HEAD가 없을 때만 `refs/remotes/origin/main`으로 대신한다. 같은 이름의 로컬 브랜치와 태그는 기본 기준점에 영향을 주지 않는다. 기준점 조회에 실패하면 이유를 적고 전체로 전환한다. 계획 줄에 실제 SHA 를 적는다. 기본 브랜치에서 아직 올리지 않은 커밋은 공통 조상 뒤에 있으므로 빠지지 않는다.
- 변경 목록: 기준점부터 작업 트리까지의 커밋·staged·unstaged 변경과 무시되지 않은 untracked 파일.
- 전체로 바꾸는 경우: 기준점을 찾지 못함, 기본 기준점(`origin/HEAD`) 조회 오류, 차이가 없음, 변경 목록·참조 조회 실패(`git diff`·`git ls-files`·`grep` 오류 — 일부만 읽은 목록으로 고르지 않는다), 삭제·이름 변경, 실행기·`case-select.sh`·`runtime-fixture.sh` 변경, 스킬 런타임(`.claude/skills/feature*/`) 변경(대부분의 스모크가 스킬 전체를 복사해 러너를 돈다), `rust/` 의 계약 엔진·공용 crate 변경, 분류하지 못한 경로.
- 좁히는 경우: 스모크 파일 자신, `tests/` 의 도우미(그것을 source 하는 도우미까지 따라간 뒤 참조하는 스모크), App Server crate(cargo 검사 + App Server 를 쓰는 스모크), 훅·`settings.json`, 문서·설치 스크립트(이름을 참조하는 스모크 — 문서의 크기·절·명령을 검사하는 `install-smoke` 가 여기에 걸린다).

### 스모크 작성 원칙

실패를 재현하는 가장 작은 픽스처와 경로를 고른다. 같은 진입점을 확인하는 기존 사례가 있으면 거기에 추가하고, 단계 사이의 연결 자체를 확인해야 할 때만 종단 스모크를 쓴다. 공용 픽스처와 한 번 빌드한 런타임을 재사용하고, 사례마다 빌드·설치하거나 임의의 `sleep`으로 기다리지 않는다. 단순화를 위해 실패 검증이나 사례 간 격리를 빼지 않는다.

### 컨벤션 린트

[conventions.md](../conventions.md)의 줄 수 한도와 작업 시간 한도는 `tests/lint-conventions.sh` 가 검사한다. 실행기는 스모크를 띄우기 전에 줄 수를, `run.json` 을 쓴 뒤에 작업 시간을 본다. 작업 시간은 작업별 CPU 시간(`user_cpu_sec` + `sys_cpu_sec`)이다. 벽시계 시간은 같은 스모크가 장비 부하에 따라 몇 배씩 달라져서 쓰지 않는다.

- 줄 수 위반이 있으면 스모크를 시작하지 않고 1 로 끝난다. 작업 시간 위반은 통과(0)를 1 로 바꾸고 `run.json` 의 `exit_code` 도 고친다. 124·125 와 기존 실패는 그대로다.
- 면제 목록(`tests/lint-conventions.exempt`)의 형식이 틀리거나 `git`·`run.json` 을 읽지 못하면 판정하지 않고 125 다.
- 면제 목록의 `lines` 항목은 기록한 줄 수보다 늘면 위반이고, 한도 안으로 들어왔는데 목록에 남아 있어도 위반이다. `time` 항목은 그 작업의 시간 위반만 면제한다.
- 줄 수만 볼 때는 `bash tests/lint-conventions.sh`, 지난 실행의 시간만 볼 때는 `bash tests/lint-conventions.sh --times <로그 디렉터리>/run.json` 을 쓴다.
- 실행기 사본만 둔 픽스처 트리처럼 린트가 없는 곳에서는 건너뛴 사실을 한 줄로 적는다.

### 사례 분할

긴 스모크는 머리 주석의 한 줄로 사례 묶음을 선언한다. 묶음마다 작업 하나가 되어 다른 작업과 같은 예산으로 돈다.

```bash
# smoke-shards: C1 | C2 C3 | C4
source "$PROJECT_SRC/tests/case-select.sh"
if smoke_case C2; then
  …
  smoke_case_done C2; fi
```

- 앞 사례의 요청·기록·변수를 읽는 사례는 같은 묶음에 둔다. 사례 사이에 쓰는 함수·변수 정의는 묶음 밖의 공용 준비에 둔다.
- 앞 사례가 만들던 상태(예: native-continuation 의 C1 이 남기던 검증자 합의)가 필요하면, 그 사례를 돌지 않는 묶음은 같은 상태를 실제 러너·훅 경로로 먼저 만든다. 체크포인트를 직접 써 넣지 않는다.
- 묶음은 맡은 사례를 `smoke_case_done` 으로 정확히 한 번씩 기록해야 통과다. 누락·중복·다른 사례가 있거나 기대 목록·기록을 읽지 못하면(정렬 같은 중간 명령의 실패 포함 — 일부만 읽은 기록으로 비교하지 않는다) `INCONCLUSIVE(cases: …)` 로 125 가 된다.
- 파일의 결과 줄은 묶음이 모두 끝난 뒤 하나만 쓴다. 파일 한도(`SMOKE_TIMEOUT_SEC`)는 묶음마다 새로 주지 않는다 — 한도는 그 파일의 묶음이 하나라도 도는 시간(묶음 구간의 합집합)에 건다. 나누지 않은 파일이 도는 벽시계와 같은 뜻이고, 대기열에서 기다린 시간은 넣지 않으며, 동시에 도는 묶음이 한도를 겹쳐 쓰지도 않는다. 각 묶음의 남은 한도는 파일별 구간 잠금 안에서 잰 시각으로, 쓴 시간을 반올림하지 않고 소수점까지 계산한다. 한도는 작업마다 단조 시계의 마감 시각(시작 시각 + 남은 한도)으로 건다: 감시자는 자기가 뜬 시각에서 마감까지 남은 시간만 자고, 스모크가 감시자보다 먼저 스스로 끝났어도 끝 시각이 마감을 넘었으면 TIMEOUT 이다. 그래서 통과한 파일의 구간 합집합은 한도를 넘지 않는다. 한도·마감·끝 시각 판정의 계산과 비교는 외부 명령 없이 셸 정수 산술(밀리초)로 한다. 묶음이 쓴 시간은 다른 묶음의 구간을 자기 시작 시각에서 잘라 센다 — 시작 시각을 잰 뒤 끝을 적은 묶음의 그 뒤 시간은 자기 구간이 세므로 빼지 않는다. 감시자의 `sleep` 이 실패하면 마감까지 잤는지 모르니 그룹을 끝내고(TERM → 유예 → KILL, 유예 중 `sleep` 이 실패하면 바로 KILL) 스모크의 종료 코드와 무관하게 `INCONCLUSIVE(감시 실패)` 다. 나누지 않은 파일도 같은 마감 시각을 쓰고, 시작·끝 시각을 읽지 못하면 INCONCLUSIVE 다. 잠금·단조 시계·구간 기록 읽기·해석·계산·시작 기록 중 하나라도 실패한 묶음은 쓴 시간을 셀 수 없으니 실행하지 않고 `INCONCLUSIVE(묶음 구간 …)` 로 125 가 된다. 구간 장부의 불변조건은 이렇다: 계획 단계가 묶음마다 '시작 전' 자리 기록(`-`)과 이름 목록을 미리 두고, 읽는 쪽은 디렉터리의 읽기·검색 권한이 없거나 목록을 읽지 못하면(`ls` 결과와 무관하게 — GNU `ls` 는 검색 권한 없는 디렉터리에서도 이름을 낸다) 목록 실패로, 기록 이름이 목록과 다르면(사라진 기록·끼어든 기록) 불일치로 본다. 기록 하나는 정확히 한 줄 `-`·`<시작>`·`<시작> <끝>` 이어야 하고(빈 기록·공백·여러 줄은 해석 실패), 시작 ≤ 끝, 시작 ≤ 지금이어야 한다. 단조 시계는 종료 코드 0 과 숫자 형식을 함께 요구하고, 끝 시각이 시작 시각보다 앞서면 시계 실패로 끝을 적지 않는다. 끝 시각·끝 기록에 실패한 묶음도 INCONCLUSIVE 다. `SMOKE_TIMEOUT_SEC`·`SMOKE_PROGRESS_SEC`·`-j` 같은 숫자 입력은 검증 직후 10진수로 바꾼다(`08`·`010` 은 8·10초). 형식이 맞는 값으로 기록을 고쳐 쓰는 위조는 장부만으로 가릴 수 없어 다루지 않는다. 시간 초과 판정은 감시자의 종료 코드(마감 도달)와 실행기 자신이 잰 끝 시각·남은 한도로 하고, `<작업>.timeout` 표식 파일은 작업을 맡은 셸이 결과 줄 전에 죽었을 때를 위한 사본이다 — 표식을 쓰지 못해도 TIMEOUT 이고, 집계는 표식과 결과 줄의 TIMEOUT 을 작업 ID 로 합쳐 한 번씩 센다. 감시자가 자기 pid 를 게시하지 못한 작업도 그 종료 코드로 알아 결과를 확정하지 않는다(MISSING). 한 작업에 사유가 겹치면 TIMEOUT(한도 초과·exit 124)이 INCONCLUSIVE 보다, INCONCLUSIVE 가 일반 실패보다 앞선다.
- 사례 선택 없이 직접 실행(`bash tests/smoke-….sh`)하면 종전처럼 모든 사례를 한 프로세스에서 순서대로 돈다.
- 새 묶음을 만들면 `bash tests/run-smokes.sh --plan <파일>` 로 작업 목록을, `bash tests/run-smokes.sh <파일>` 로 각 묶음이 혼자 통과하는지를 확인한다.

나뉜 파일: `smoke-native-pipeline`(P1~P9, 5묶음), `smoke-native-continuation`(C1~C15, 5묶음), `smoke-native-continuation-delivery`(C16~C23, 3묶음 — 두 파일은 공용 준비를 `tests/native-continuation-fixture.sh` 에서 source 한다), `smoke-install-migration`(M1~M3 · M4 · M4 지점 행렬 네 몫 · M6·M5 의 7묶음), `smoke-native-discard-recovery`(R1~R3 · R4 · R4b · R5~R6 의 4묶음), `smoke-chain-recovery-lineage`(chain · matrix · records · removal 의 4묶음), `smoke-chain-recovery-lineage-outcomes`(unsafe · outcomes · text 의 3묶음), `smoke-chain-recovery-lineage-final`(baseline · final 의 2묶음), `smoke-chain-recovery-replan`(preserve · late · stale · holds 의 4묶음), `smoke-chain-recovery-replan-journal`(journal-a · journal-b · journal-stops · guards · release 의 5묶음 — 두 계열은 공용 준비를 `tests/chain-recovery-lineage-fixture.sh`·`tests/chain-recovery-replan-fixture.sh` 에서 source 한다), `smoke-runtime-rebind`(5묶음), `smoke-doc-gap-scope-extension`(apply · recovery · binding · restart · restart-late · record 의 6묶음), `smoke-doc-gap`(review · worker · reuse 의 3묶음), `smoke-apply-decision`(gap · resume · routed 의 3묶음), `smoke-fast-check`(gate · fix 의 2묶음), `smoke-unit-contract`(flow · stale · impact 의 3묶음 — 완료 뒤 review 에서 멈춘 상태를 만드는 RV 는 stale·impact 에서 함께 돈다), `smoke-native-worker`(flow · delivery · rotation 의 3묶음), `smoke-native-worker-rotation`(e2 · n · c14 의 3묶음), `smoke-contract-change-txn`(보관 2 · 복원 3 · 적용 3 · 되돌림 2 몫과 ledger-lf 의 11묶음), `smoke-review-resolution`(fix · decide · gates · accept 의 4묶음), `smoke-implementation-units`(units · fix · session · session-codex 의 4묶음), `smoke-contract-authoring`(chain · draft · late 의 3묶음 — 두 번째 프로젝트를 만드는 A11 은 draft·late 에서 함께 돈다), `smoke-verification-gates`(flow · evidence 의 2묶음), `smoke-baseline-check`(baseline · verify 의 2묶음 — 둘은 공용 준비를 `tests/verification-gates-fixture.sh` 에서 source 한다). 묶음마다 준비를 다시 하므로 묶음 수는 CPU 합과 꼬리 시간의 균형으로 정한다 — 전체 실행이 처리량에 묶여 있으면 묶음을 늘려도 빨라지지 않는다.

install-migration 의 M4 행렬은 정상 이관의 `migration.json` 단계 수 S 로 지점 S + 4 개를 정하고, 지점마다 일반 실패와 강제 종료를 넣어 2 × (S + 4) 건을 지점·유형별로 기록한다. 각 몫은 자기 기대 집합과 기록이 정확히 같아야 통과하고, 기록에서 한 건을 빼거나 겹친 사본을 대조가 거부하는지도 매번 확인한다.

### 사용자 결정과 중단 복구

실제 모델을 호출하지 않고 임시 Git 저장소에서 실행한다. 아래 명령은 전체 검사와 같은 실행기를 사용한다.

```bash
bash tests/run-smokes.sh --strict-selectors tests/smoke-decision-consistency.sh tests/smoke-doc-gap-evidence.sh tests/smoke-apply-decision.sh tests/smoke-apply-escalation.sh
bash tests/run-smokes.sh --strict-selectors tests/smoke-next-action.sh tests/smoke-compaction-recovery.sh tests/smoke-native-continuation-delivery.sh:C17
bash tests/run-smokes.sh --strict-selectors tests/smoke-chain-recovery-decisions.sh tests/smoke-chain-recovery-lineage-outcomes.sh:outcomes-stops tests/smoke-implementation-units.sh:session
```

- `doc-gap-fixture.sh`는 워커·리뷰 gap의 원본과 모의 CLI를 준비한다. 인용 판정, 답 적용, 기존 재개 검사가 같은 입력을 사용한다.
- `smoke-decision-consistency.sh`는 연결된 계약·기존 답·동시 제출한 답과의 충돌 판정을 독립적으로 검사한다. `smoke-apply-escalation.sh`는 게스트 권한이 뒤집히는 실제 러너 입력에서 게시 전 중단과 수동 수정 후 재개를 검증한다.
- `user-escalation-fixture.sh`는 설계·구현 합의 중단을 재현한다. 기록 전용과 한 번에 적용하는 경로에서 원래 BLOCK 보존을 확인한다.
- `smoke-apply-decision.sh`의 `gap`은 권한·범위·입력 거부, `resume`은 기록 직후 중단과 부분 답변의 범위 승인 대조, `routed`는 공백과 작은따옴표를 포함한 worktree에서 명령 재현을 맡는다.
- `smoke-chain-recovery-decisions.sh`는 승인된 복구 중 발생한 인용·새 질문·범위 확장의 결속을 검사한다. 같은 입력과 달라진 입력은 별도로 검증한다.

### PR에서 실행하는 전체 검사

[Full smokes](../.github/workflows/smokes.yml)는 Rust 검사와 빌드를 한 번 수행하고, 실행 권한을 보존한 런타임을 모든 작업에 전달한다. `--full --plan --json`에 들어 있는 파일을 묶음 수가 많은 순서로 최대 아홉 그룹에 돌아가며 배정한다. 새 파일도 자동으로 포함되며, 파일별 한도와 결과 집계를 위해 같은 파일의 사례는 한 그룹에서 전부 실행한다. 각 그룹은 전달받은 런타임을 검증하고 `--strict-selectors`로 파일을 실행한다. 한 그룹이 실패해도 나머지 그룹은 끝까지 실행한다.

### 좋은 테스트 — 실제 오류를 재현하는 사례

| 검사 | 보존할 동작 | 확인 근거 |
|---|---|---|
| `smoke-chain-recovery-evidence.sh:input-bindings` | 러너 자신의 상태 기록은 검사 입력에서 제외하고 실제 무시된 입력 파일의 변경은 감지한다. | 2026-12-25 실패. `467854c` 직전의 입력 탐색 코드로 같은 실패를 재현했다. |
| `smoke-prompt-docs-contract.sh` 15(f) | 실제로 읽는 참조 문서의 한 줄이 1,500바이트를 넘으면 위치를 보고한다. | 2026-12-17 설치 검사에서 1,625바이트 줄을 검출했다. 별도 파일로 분리된 검사에서도 재현했다. |
| `smoke-runner-watch.sh` 1 | 정체 보고에 러너와 자식 프로세스를 함께 남긴다. | 2026-12-04 정체 헤더만 관찰된 실패 이후 `ff6799d`에서 트리와 헤더를 함께 출력한다. |
| `smoke-run-smokes.sh` 16 | 호출자 등록부의 동시 갱신은 허용하고 격리 홈에 대한 쓰기는 실패시킨다. | 2026-12-21 실제 홈 변경 때문에 전체 검사가 실패했다. `83bbd8e`에 동시 갱신 재현 사례가 있다. |
| `smoke-run-smokes.sh` 13c·44 | 즉시 끝나는 명령에서 감시자가 신호를 놓치거나 자식 프로세스를 남기지 않는다. | 13c는 `b3067d9`에서 신호 경합 수정과 함께 추가했고, 44는 `467854c`에서 스모크 실행기까지 확장했다. |
| `smoke-watch-register.sh` W5 | 임시 프로젝트로 사용자의 감시 목록을 오염시키지 않는다. | `c0c1cdf` 전의 등록 함수를 사용하면 임시 저장소가 등록되어 실패한다. |
| `watch_closure_finishes_only_the_bound_stopped_run` | 종료된 실행에 과거 질문을 다시 표시하지 않는다. | `26eddd8`의 회귀 검사. 종료된 행에 대기 중인 질문을 다시 넣으면 실패한다. |

### 진행 출력과 기록

- 시작할 때 프로파일·파일 수·작업 수·동시 실행 수·로그 경로를 출력한다. 실행 중에는 `SMOKE_PROGRESS_SEC`(기본 30, 0 이면 끔)마다 stderr 에 완료/전체·실행·대기·실패 수와 오래 도는 작업 셋(경과, 마지막 `[SMOKE PASS]`·`ok:` 줄)을 적는다. 진행 줄은 결과 줄과 `summary.txt` 에 섞이지 않는다.
- 로그 디렉터리: `summary.txt`(파일 단위 결과), `jobs.txt`(작업 단위 결과), 작업별 로그, `plan.json`(계획), `run.json`(작업별 시작·끝·종료 코드·결과·받은 한도(초, 소수)·사용자/시스템 CPU 초·로그, 최대 동시 작업 수, 작업 시간 합, CPU 합, 가장 긴 작업 다섯, cargo 단계별 시간). 두 JSON 의 `caller` 는 이 실행을 부른 쪽이다. /feature 러너가 부르면 `runner:<러너가 남긴 테스트 로그 경로>` 이고(`units/<id>/targeted-test-NN.log`, `reviews/verify-….log`), 그 밖(워커가 직접 돌린 확인, 사람)은 `null` 이다. 같은 작업이 `null` 실행과 바로 뒤의 `runner:` 실행에 모두 있으면 겹쳐 돌린 후보다. 이름이 같다는 것만으로 불필요한 실행이라고 단정하지 않는다.
- 실패한 작업은 로그 끝 20줄, 첫 실패 표시(`[SMOKE FAIL]`·`FAIL:`), 재현 명령(`bash tests/run-smokes.sh --strict-selectors <파일>:<사례>`)을 보여 준다.
- 작업별 시간은 `.agent-work/smoke-timings.tsv`(`<작업 ID>\t<초>\t<상태>`)에 쌓고 긴 작업부터 넘기는 데 쓴다. 통과 시간이 있으면 실패·중단 시간으로 덮지 않는다. 같은 저장소의 실행끼리는 잠금 뒤 합친다. 한 파일에서 선택한 묶음의 기록 시간 합이 파일 한도에 닿으면 가장 긴 묶음 순위에 그 파일의 작업을 모은다. 한도를 따로 늘리지 않고 가능한 한 동시 실행하도록 배정한다. 정렬이 실패하거나 작업 집합과 다른 목록을 내면 알리고 계획 순서로 돈다. 작업 집합은 정렬 전에 확정하고 누락(MISSING)·결과 단위 대조의 기준으로 쓴다.
- 계획·판정·집계의 목록 계산(묶음 선언·작업 목록·사례 기록·결과 줄 대조·중복·시간 초과 수)은 중간 명령의 실패까지 본다. 실행 전 계산이 실패하면 125 로 아무것도 실행하지 않고, 실행 뒤 집계가 실패하면 결과를 확정하지 않고 125(시간 초과가 확인됐으면 124)로 끝난다.

### 워커와 러너의 중복 실행 관측

`python3 tests/worker-overlap.py <.agent-work 디렉터리>...` 는 이미 있는 기록(native 요청·unit 계약·러너의 테스트 기록·비용·워커 전사)만 읽어, 명시적인 smoke 파일·사례 선택자가 겹친 후보와 그 명령의 대기시간, 워커 시간·비용, 수정 턴과 러너 실패, 경과 시간을 센다. 파일·사례는 정확히 비교하며 축약·패턴·변수·복합 명령, 손상되거나 종료가 확인되지 않은 전사는 미관측이다. 선택자 일치만으로 입력(tree·데이터·환경)이 같은 중복 실행이라고 확정하지 않는다. 모델과 테스트를 부르지 않는다.

- 규칙(전사에 실린 문구로 가른다)·모델·턴 종류·targeted 목록 크기가 같은 칸끼리만 비교한다. 어느 한쪽이 20턴보다 적으면 "미확인" 으로 둔다. 과제가 서로 다른 관찰 자료라 차이가 나와도 규칙의 효과를 증명하지는 않는다.
- 러너 이력은 정상적으로 읽은 빈 파일만 0건으로 센다. 누락·읽기 실패·손상된 행이 있으면 JSON의 `runner_tests`·`runner_failures`는 `null`, 텍스트는 `미관측`이며 사유를 남긴다. `runner_observed_tests`·`runner_observed_failures`는 읽힌 유효 행만 센 하한이고, `runner_history_complete`·`runner_history_issues`가 파일/행별 완전성과 사유를 구분한다. 이는 남아 있는 이력의 읽기 완전성이지 과거 실행의 무결성을 증명하지 않는다.
- 종전 도구의 196턴·94턴(48%)·297분 집계는 파일명 부분 일치에 의한 오탐이 있어 중복 실행 기준값으로 사용하지 않는다. 수정한 정확 비교로 다시 관측하기 전에는 유효한 기준값이 없다. 작은 과제로 종전 규칙과 새 규칙을 비교한 실모델 실험 두 번(규칙마다 5회씩)은 양쪽 모두 0회라 차이를 확인하지 못했다. 실험한 문구는 지금 문구의 앞 판이다.
- 겹친 시간이 줄지 않거나 수정 턴·러너 실패가 늘면 워커 규칙 커밋만 되돌린다. 다른 수정은 그 커밋에 기대지 않는다.

### 측정 절차

- 비교는 같은 장비·같은 `-j`·같은 캐시 상태에서, 다른 스모크 실행이 없을 때 기준본과 후보를 연달아 돌린다. 기준본은 별도 worktree(`git worktree add --detach <경로> <커밋>`)에 둔다.
- `run.json` 의 `wall_sec`(실행기 시작부터 끝까지, 단조 시계), `job_sec_total`, `cpu_sec_total`, `max_concurrent`, `longest` 를 적는다. 병렬 작업 시간의 합은 단축률에 넣지 않는다.
- cold 는 `rust/target` 이 빈 새 worktree 에서, warm 은 한 번 돌린 뒤 같은 입력으로 잰다. 기존 개발 캐시는 지우지 않는다.

## 개별 스모크

```bash
bash tests/run-smokes.sh             # 무과금 스모크 전체를 병렬로(-j N, 이름 패턴 인자 가능). 시작할 때 rust/ 의 cargo fmt·clippy·test·release 빌드를 한 번 하고 런타임을 bin/ 에 스테이징한다(테스트에는 cargo 와, 가짜 App Server·기준 JS 용 node 가 필요하다). LLM 호출 없음
bash tests/run-smokes.sh install-smoke          # 첫 설치(install.sh — 실패·반복·실제 cargo 빌드 1회), init 의 훅 등록 검사, 프로젝트 사본의 설정 로드·러너 시작·삭제 가드. LLM 호출 없음
bash tests/smoke-live-log.sh                   # live.log 아카이브·중첩 tee 중복 방지, feature-live 저장소별 단일 실행 lock. LLM 호출 없음
bash tests/smoke-review-loop-scope.sh          # 리뷰 루프의 리뷰어 계약 연계 검사, 범위 밖 변경·index 변경·기준선 변조의 보존 중단. LLM 호출 없음
bash tests/smoke-regression-approval-gate.sh   # 유료 회귀 승인 게이트(차단·1회용 소모). LLM 호출 없음
bash tests/smoke-usage-recorder.sh             # usage telemetry recorder 의 기록 함수. LLM 호출 없음
bash tests/smoke-prompt-docs-contract.sh       # 프롬프트 철학 가드, SKILL.md·참조 문서·사용자 문서의 크기·절·명령 검사. LLM 호출 없음
bash tests/run-smokes.sh smoke-version-store    # feature-skill update·rollback·status: 실패·강제 종료·동시 실행에서 기본 버전 보존, 손상된 버전, 진입 문서. LLM 호출 없음
bash tests/run-smokes.sh smoke-shared-layout    # 버전 디렉터리에서 실행: 경로 확정, 설정 우선순위, manifest 검증, 실행 파일 재검증, 쓰기 없음. LLM 호출 없음
bash tests/run-smokes.sh smoke-feature-binding  # 피처의 버전 결속과 entry·run·exec 의 선택: 동시 시작, 업데이트 경합, 실패 코드, archive. LLM 호출 없음
bash tests/run-smokes.sh smoke-hook-delegation  # 위임 훅: 두 버전·두 저장소의 이벤트를 섞어도 결속된 버전이 처리, 정하지 못하면 dispatch 거부. LLM 호출 없음
bash tests/run-smokes.sh smoke-project-init     # init(없는 파일만 생성, 재실행 무변경, 두 저장소의 독립)과 status 의 프로젝트 부분. LLM 호출 없음
bash tests/run-smokes.sh smoke-install-migration # 종전 설치의 이관: 고친 파일·설정 차이·보류·단계마다 실패와 강제 종료 뒤 복구. LLM 호출 없음
bash tests/run-smokes.sh smoke-shared-pipeline  # 공용 배치 종단: 진행 중에 업데이트해도 프로젝트 사본·단일 버전 실행과 단계·호출 수·거부가 같다(App Server turn, native 인계와 자동 재개, 검사 위반, 범위 밖 변경, 승인 뒤 변경, finalize). LLM 호출 없음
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
bash tests/smoke-verification-gates.sh    # 검증 게이트: Unit 정적 검사, mock LLM 호출 수 비교 출력. LLM 호출 없음
bash tests/smoke-risk-verify.sh           # 검증 게이트: 위험도별 추가 검증, mock LLM 호출 수 비교 출력. LLM 호출 없음
bash tests/smoke-baseline-check.sh        # 기준선 사전 검사·검사 설정 요약과 필수 검사·최종 verify 의 기준선 귀속. LLM 호출 없음
bash tests/smoke-post-run-report.sh       # DONE 뒤 사후 분석 보고서: 비용 집계 일치·재실행 0회·손상 기록·부모 원장. LLM 호출 없음
bash tests/smoke-tool-output.sh           # 러너 출력 표현 훅: 유효한 foreground 출력만 결과 블록·필수 줄·검증된 원문 경로로 교체, interrupted·background·이미지·블록 0/2개·섞인 명령·원문보다 크지 않은 표현·Agent/SendMessage·저장 실패·sha 불일치는 원출력 + 진단 행, 한도 넘는 stderr 의 필수 줄 보존. LLM 호출 없음
bash tests/smoke-compaction-recovery.sh   # 조기 압축 설정 조회·후보 검사(설정 불변), 압축 복구 projection(PREPARED·살아 있는 감시자·감시 기록 없는 RESULT_READY·lstart 불일치·두 피처·NEED_USER·결속 없음·child), PreCompact 지침, 압축 분석. LLM 호출 없음
bash tests/smoke-parent-usage.sh          # 부모 오케스트레이터 사용량: 합성 전사의 귀속(피처·shared·창 안 미귀속·미관측 세션), 스트리밍·재개·잘린 줄 멱등 수집, 가격 estimated/unknown·보조 호출 분리, 목적·지표, --cost-report·analyze 쓰기 없음·compare 라벨, 본문 미저장. LLM 호출 없음
bash tests/smoke-check-plan.sh            # 검사 계획 사전 전달·검사 진단 요약: 미설정 무변화, 워커 첫 턴 전 안내, 안내 문서 경로 검증, 10,000줄 로그 요약, 판정은 종료 코드. LLM 호출 없음
bash tests/smoke-native-agent-definitions.sh # native agent 정의 사전 준비(prepare-agents·설치)·등록 증거 게이트(NATIVE_AGENT_RESTART_REQUIRED — 요청 발행 전·유료 호출 전, PREPARED 만 확인(합의 루프 단독 실행 포함)·DISPATCHING 이후 불간섭). LLM 호출 없음
bash tests/smoke-native-bridge-recovery.sh  # native bridge 단독 복구 명령(redispatch·discard): 절대 경로 재진입·worktree 루트 격리·Agent 정의 미발견. LLM 호출 없음
bash tests/smoke-native-cost-budget.sh      # 비용 예산 admission: 역할 호출 직전의 예산 판정·미관측 정책·검사 지점. LLM 호출 없음
bash tests/smoke-cli-exit-mismatch.sh     # 편집 역할이 변경을 만든 뒤 non-zero 로 끝나도 같은 편집을 반복하지 않음(WORKER_OUTCOME_UNCERTAIN·검증자/리뷰어 게이트). LLM 호출 없음
bash tests/smoke-ntfy-notify.sh           # DONE 완료 ntfy 푸시 알림: 발송 1회·본문·타임아웃·미설정/HTTP 실패 무해·중복 방지·토큰 미노출·알 수 없는 OS에서도 발송. LLM/실제 HTTP 호출 없음
bash tests/smoke-codex-app-server.sh      # Codex App Server backend: 가짜 App Server 프로세스로 핸드셰이크·신규/재개·스키마·역할 정책(agents.enabled 누출 없음)·크래시 재개(추가 turn 0회)·완료 분기·backend 변경·격리·설치·사용량(누적값 차이·unknown). LLM 호출 없음
bash tests/smoke-codex-app-server-gates.sh     # Codex App Server backend: 리뷰·합의 루프 통합, 하위 Agent 금지, 읽기 전용 스냅샷, 편집 역할의 필수 훅 게이트. LLM 호출 없음
bash tests/smoke-codex-app-server-lifecycle.sh # Codex App Server backend: 단독 명령, thread 보관, 퇴화 감시, 승인 거절 경쟁, reconcile, 역할별 서비스 등급. LLM 호출 없음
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
bash tests/run-smokes.sh smoke-native          # native Agent 전 구간: 브리지·훅, 자동 재개(깨우기 대기 예산 포함), 백그라운드 대기 중 중간 종료, 워커(unit·가드·세대 교체), 파이프라인 종단. LLM 호출 없음
bash tests/run-smokes.sh smoke-native-discard-recovery # 버린 워커 요청이 있는 사슬 복구: 계획·승인·중단·재개, 증명되지 않는 시도의 사유별 거부, 이전 형식의 기록. LLM 호출 없음
bash tests/run-smokes.sh smoke-chain-recovery-lineage # 사슬 복구의 재사용 판정(이 이름으로 시작하는 세 파일): 뒤 unit 이 고친 파일, 끊긴 계보, 없어진 결과, 유실·변조, 최종 검사와 마지막 수리. 기준 커밋의 실패와 대조. LLM 호출 없음
bash tests/run-smokes.sh smoke-chain-recovery-replan # 복구 세대의 후속 계획·해제(이 이름으로 시작하는 두 파일): 승인 무효, 단계마다 강제 종료와 재개, 이어받는 예산, 재검증 의무, 조회와 실행의 같은 판정. LLM 호출 없음
bash tests/smoke-chain-recovery-evidence.sh # 작은 기록 픽스처: PASS 계보·구버전 호환, 해제 의무, 폐기 호출 예산, context 순서, 환경 실패 분류. 빌드·LLM 없음
bash tests/run-smokes.sh smoke-runtime-rebind   # 멈춘 피처의 재결속: 조회·승인·적용·finalize, 거부와 보류, 단계마다 강제 종료와 재개, 남은 옛 러너, 새 세대의 워커 세션. 옛 러너 식별은 macOS 에서만 통과로 센다. LLM 호출 없음
bash tests/run-smokes.sh smoke-runtime         # 런타임 로더, 실행 파일 검증, 업그레이드. LLM 호출 없음
bash tests/run-smokes.sh parity                # 고정된 기준 JS 와 Rust 실행 파일의 차등 시험. INCONCLUSIVE 는 아래 "차등 시험의 판정 불가". LLM 호출 없음
bash tests/smoke-contract-authoring.sh         # 계약 초안 작성·수용과 단계 진입. LLM 호출 없음
bash tests/smoke-contract-evidence.sh          # 계약 변경 영향 근거: 검색 결과와 앞뒤 줄, 초안 재조회, 재검색 생략, 검증자 안내. LLM 호출 없음
bash tests/smoke-feature-contract.sh           # 계약 codec·canonical·스키마·검사기·diff·journal. LLM 호출 없음
bash tests/smoke-consensus-isolation.sh        # 합의 루프의 판정 격리. LLM 호출 없음
bash tests/smoke-design-revision-model.sh      # DESIGN_REVISION_MODEL 이 디자이너 호출에만 쓰이는지. LLM 호출 없음
bash tests/smoke-reference-code.sh             # 참조 코드 블록의 병합·지문·렌더링. LLM 호출 없음
bash tests/smoke-test-timeouts.sh              # targeted test·최종 verify 의 시간 한도와 불명 종료. LLM 호출 없음
bash tests/smoke-runner-watch.sh               # 러너 무진행 감시. LLM 호출 없음
bash tests/smoke-lint-conventions.sh           # 컨벤션 린트의 줄 수·작업 시간 판정, 면제 목록, 실행기 연결. LLM 호출 없음
bash tests/smoke-worker-guard.sh               # codex 워커 가드의 우회 차단. LLM 호출 없음
bash tests/smoke-feature-patch.sh              # /feature-patch 페이지 빌드. LLM 호출 없음
bash tests/smoke-delivery-compare.sh           # 역할 전달량 비교 도구의 집계. LLM 호출 없음
bash tests/run-smokes.sh smoke-regression-conditions # 유료 회귀의 실행 조건(production·override·--resolve), NOT_RUN, 실행 기록의 요청값·관측값. LLM 호출 없음
bash tests/worker-regression.sh --conditions production --resolve   # 세 회귀 공통: 조건·요청 설정·대체 경계만 기록한다. LLM 호출·승인 소모 없음
touch .claude/ALLOW_REAL_LLM_REGRESSION   # 유료 회귀 1회 승인 — 사용자 지시 후에만. 없으면 회귀 스크립트가 exit 3 으로 차단
bash tests/validator-regression.sh   # 검증자 판정 감도. 사례당 실제 검증자 호출 1회
bash tests/reviewer-regression.sh    # 리뷰어 판정 감도. 사례당 실제 리뷰어 호출 1회
bash tests/worker-regression.sh      # 워커 material-contract 충실도. 사례당 실제 WORKER_MODEL 호출 1회 (production run_worker 경로), 판정은 deterministic
bash tests/validator-regression.sh -j 3   # 세 회귀 모두 -j N(기본 1 = 직렬, 최대 4)으로 사례를 동시에 돌린다. 승인 1회로 전체 실행
```

### 차등 시험의 판정 불가

`smoke-app-server-parity` 의 가짜 서버는 호출 기록이 `RUNNING` 이 된 뒤에 이벤트를 보낸다. 한도(`FAKE_PARITY_SYNC_MS`) 안에 그 상태를 보지 못하면 로그에 `parity-wait-expired` 를 남기고 보낸다. 이런 사례는 비교하지 않고 `INCONCLUSIVE: <사례>: …` 줄로 알리며, 통과 수에도 넣지 않는다. 실패한 사례가 있으면 1, 없으면 125 로 끝난다. 두 런타임의 차이로 읽지 않는다. 이 스모크만 다시 돌리고, 같은 사례가 되풀이되면 런타임이 `RUNNING` 을 기록하는지 본다.

### 두 배치의 픽스처

- **사본의 설정**: 작업 트리의 스킬을 복사한 스모크는 바로 `config_fixture_reset <사본의 config.sh>` 를 부른다(`tests/config-fixture.sh`). 사용자의 알림 토픽이나 명령이 사본에 남지 않게 한다. 빠뜨리면 `smoke-config-fixture` 가 파일과 줄을 대며 실패한다.
- **프로젝트 사본**: 기존 파이프라인 스모크는 사본 배치를 계속 시험한다. `bash tests/embedded-install.sh <git 저장소> [소스 트리]` 가 사본을 만든다. 테스트 전용이며 있는 파일을 덮어쓰므로 새 저장소에만 쓴다.
- **공용 배치**: `tests/shared-layout-fixture.sh` 를 source 한다(`tests/runtime-fixture.sh` 를 먼저). `shared_layout_version` 이 작업 트리로 버전을 조립하고 `shared_layout_project` 가 그 버전을 쓰는 프로젝트를, `shared_layout_feature` 가 결속된 피처를 만든다. 실제 두 버전이 필요하면 `shared_layout_repository` 로 임시 소스 저장소를 만들어 `update` 로 설치한다.
- **실제 홈 보호**: 관리 명령을 쓰는 스모크는 맨 앞에서 `shared_layout_home <임시 디렉터리>` 를 부르고 `shared_layout_manage` 로만 실행한다. `tests/run-smokes.sh` 는 실행별 빈 `HOME` 아래로 XDG·Claude·Codex 경로를 돌리고, 스모크와 Rust 테스트·스테이징에는 쓸 수 없는 저장소 경로를 준다. Rust 도구 설치·캐시(`CARGO_HOME`, `RUSTUP_HOME`)는 기존 값을 유지한다. 격리 홈의 기본 저장소·진입 문서·명령 링크가 생기면 실패하며, 호출자 홈의 런타임과 Watch 등록부는 읽거나 해시하지 않는다. 중첩 실행도 별도 홈을 쓴다.

실제 Claude Code 의 Agent 등록, 세션 재시작 뒤 재개, 자동 깨우기는 스모크로 확인하지 못한다. 필요하면 사용자 승인 뒤 최소한의 실모델 호출로 확인하고, 확인하지 않은 것은 [installation.md](installation.md#확인한-범위)처럼 미확인으로 적는다.

유료 회귀의 `-j N` 은 사례를 동시에 N 개까지 돌린다(`tests/regression-pool.sh`). 2 이상이면 첫 사례를 혼자 먼저 돌리고, 그 사례가 실행·출력 오류로 끝나면 나머지를 띄우지 않는다. 하네스나 환경 결함이 여러 유료 호출을 한꺼번에 태우지 않게 하려는 것이다. 검증자의 Round 2 사례는 선행 대조군이 모두 끝난 뒤 두 번째 단계에서 돈다. 사례 출력은 끝난 순서대로 사례 단위로 묶여 나오고, 마지막 집계는 사례 순서다.

회귀는 기본으로 운영 `config.sh` 의 역할 모델, effort, CLI 를 쓴다. 더 싼 설정으로 돌리려면 `tests/regression.config.sh` 에 `REGRESSION_<ROLE>_MODEL|EFFORT|CLI`(ROLE: `VALIDATOR`, `REVIEWER`, `FIXER`, `WORKER`)를 적는다. 빈 값은 운영 값 그대로이고 운영 `config.sh` 는 바뀌지 않는다(다른 파일은 `REGRESSION_CONFIG_FILE=…`). 파일은 source 하지 않고 값만 읽으며, 모르는 키·잘못된 값은 승인 파일을 소모하기 전에 멈춘다. 덮어쓴 값은 시작과 마지막 집계에 `[REGRESSION CONFIG]` 로 표시된다. 운영과 다른 모델로 돈 결과는 하네스·픽스처 확인일 뿐 운영 설정의 판정 증거가 아니다.

실행 조건은 `--conditions override|production` 으로 고르고, 옵션은 인자 어디에 적어도 된다.

- `override`(기본): 위 덮어쓰기를 적용한다. 워커·리뷰어 회귀와 검증자 Round 2 사례는 backend 를 `legacy_cli`/`legacy_exec` 로 강제하며, 그 사실을 `backend 강제` 로 표시한다.
- `production`: 덮어쓰기도 강제도 없이 평가 역할의 모델, effort, CLI, backend 를 운영 `config.sh` 그대로 쓴다. `REGRESSION_CONFIG_FILE` 과 함께 쓰면 멈춘다.

그 조건의 backend 를 스크립트가 직접 몰 수 없으면 다른 backend 로 바꾸지 않고 사례를 `NOT_RUN` 으로 남긴다. 통과나 실패로 세지 않고, 실패가 없으면 exit 4 로 끝난다. 고른 사례가 모두 `NOT_RUN` 이면 승인 파일도 소모하지 않는다.

- `BACKEND_NOT_HEADLESS:native`: native Agent 는 대화형 메인 세션만 실행할 수 있다. 운영 워커가 Claude 모델이면 워커 회귀가 여기에 해당한다.
- `FIXTURE_NEEDS_CLI_BACKEND:<backend>`: Round 2 사례의 가짜 Round 1 호출은 CLI 규약만 흉내 낸다. 평가 역할의 backend 가 `codex_cli`·`claude_cli` 로 확인될 때만 띄운다(`app_server`, `unresolved` 등은 여기에 걸린다).
- `FIXTURE_ROLE_NOT_COVERED:<ROLE>=<cli>(fake:<cli>)`: 가짜가 대신하는 역할이 가짜가 받지 않는 CLI 로 간다. 검증자 Round 2 는 검증자가 codex, 디자이너(`DESIGN_REVISION_MODEL`·`DESIGNER_CLI`)가 claude 여야 한다. 그 밖이면 디자이너 호출이 가짜 codex 를 지나 실제 codex 로 나간다.

회귀가 기록하고 사례에 넣는 설정은 이 프로젝트에서 러너의 로더가 줄 설정이다. 실행마다 한 번, 로더를 흉내 낸 새 bash 에서 얻는다. 지금 환경을 물려받고(사례 실행이 물려받는 것과 같다) 프로젝트 루트를 cwd 로 두며, 설정 파일은 운영 `paths.sh` 가 고른다. 이 저장소처럼 스킬의 소스 저장소면 `.claude/feature/config.sh`, 아니면 스킬의 `config.sh` 다. 로더처럼 소유권 판정을 먼저 하고, 러너의 셸 옵션(`set -euo pipefail`)으로 출력을 버린 채 source 한다. CHANGE_ME 가드는 거치지 않는다. 사례가 `TEST_CMD`·`LINT_CMD` 를 `true` 로 채우고, 역할 모델·effort 의 CHANGE_ME 는 승인 뒤 따로 본다.

결과는 정적 스냅샷이다. source 가 만들거나 바꾼 셸 변수만 다시 source 해도 같은 값이 되는 대입으로 적는다(`export` 는 그대로, 사라진 이름은 `unset`). 셸 내부 변수와 로더 경로 변수는 뺀다. 값 안의 로더 경로(`$PROJECT_ROOT`, `$FEATURE_SKILL_DIR`)는 변수 참조로 남겨, 사례의 로더가 사례 경로로 채운다(`CONVENTIONS_FILE` 등). 하네스가 스냅샷을 읽을 때는 로더가 정한 두 값을 준다. 역할 라우팅 값(`*_MODEL`, `*_EFFORT`, `*_CLI`, `*_SERVICE_TIER`, `CLAUDE_BACKEND`, `CODEX_BACKEND`, `CLAUDE_BIN`, `CODEX_BIN`)은 참조 없이 운영 값 그대로 적는다. 예를 들어 `VALIDATOR_MODEL="$FEATURE_SKILL_DIR/…"` 는 기록과 사례 모두 로더가 준 전체 경로다. 그래서 `export` 줄, 같은 이름의 여러 줄(마지막 값), `CODEX_BACKEND="${CODEX_BACKEND:-app_server}"` 같은 확장, cwd 나 파일에 따라 갈리는 값도 프로젝트 루트에서 러너가 보는 값 그대로 기록되고, 사례는 파일을 복사한 뒤에도 같은 값으로 돈다. 함수 정의, 연관 배열, 정수·읽기 전용 같은 속성처럼 스냅샷으로 옮길 수 없는 것이 있으면 승인 파일을 소모하기 전에 멈춘다. 이 스냅샷이 운영 설정이고, override 조건은 그 위에 덮어쓰기를 합친다. 라우팅은 운영 `router.sh` 에 묻는다. `compare` 명령은 결과 파일만 대조하므로 설정을 읽지도 실행하지도 않는다. 옵션(`-j`, `--conditions`)을 `compare` 앞에 적어도 같다. 임시 설정 파일은 만든 자리에서 절대 경로로 바꾸므로 `TMPDIR` 이 상대 경로여도 된다.

설정 파일을 끝까지 source 하지 못하면(경로 확정 실패, 소유권 판정, 문법 오류, `return N`(설정이 `set +e` 를 한 뒤여도), 마지막 명령이나 `set -e` 아래 명령의 실패, 도중 `exit`, 스냅샷 쓰기 실패) `[FAIL] CONFIG_SOURCE_FAILED` 로 멈추고 exit 1 로 끝난다. `--resolve` 도 기록을 남기기 전에 같은 곳에서 멈춘다. 띄울 사례의 요청 설정(모델, effort, CLI, backend)을 정하지 못해도 `[FAIL]` 로 멈추고 exit 1 로 끝난다. 빈 모델·effort, 라우터가 받지 않는 값이 여기에 해당하고, `--resolve` 는 기록에 `unresolved` 와 오류를 남기고 exit 1 로 끝난다. 어느 쪽이든 승인 파일은 소모하지 않는다.

승인 파일을 소모하기 직전에 공용 도구와, 띄울 사례의 평가 역할이 쓰는 CLI 실행 파일만 설치를 확인한다. `CLAUDE_BIN`·`CODEX_BIN` 은 스냅샷을 만든 셸이 그 설정의 PATH 와 변수로 절대 경로를 정해 둔다. 상대 경로는 프로젝트 루트 기준이고 이름만 적은 값은 그 설정의 PATH 에서 찾는다. 없거나 실행할 수 없으면 여기서 멈춘다. 래퍼는 그 절대 경로를 부른다. 평가 역할이 쓰지 않는 CLI 가 없으면 그 CLI 자리의 래퍼는 호출을 거절한다. 사례는 스냅샷을 복사한 뒤 `config_fixture_set` 으로 고친다. 프로젝트 검사 명령(`TEST_CMD`·`LINT_CMD` 는 `true`, `CONTRACT_PREFLIGHT_CMD`·`FAST_CHECK_CMD`·`UNIT_CHECK_CMD`·`RISK_VERIFY_CMD` 는 빈 값)은 원본 저장소의 파일을 부르므로 사례에서 끈다. 사례 준비(파일 복사, 계약 수용, 가짜 합의와 임시 설정 복원)가 끝난 뒤, 평가 역할에 닿는 호출 바로 앞에서 러너의 로더로 사례 디렉터리의 설정을 읽어 가짜·래퍼라고 계획한 역할이 실제로 그 실행 파일로 가는지(`role_bin`) 확인한다. 사례 파일이 로더의 설정 파일 선택을 바꿀 수도 있어서다. 평가 역할은 실행 파일이 같아도 backend 가 다를 수 있으므로 모델, effort, CLI, backend 도 기록의 `requested` 와 대조한다. 하나라도 다르면 아무것도 부르지 않고 `ERROR` 로 끝나며, 이유(`FIXTURE_ROUTE_MISMATCH`)에 다른 필드를 적는다. 리뷰어·워커 회귀의 impl 합의 준비는 검증자를 `VALIDATOR_CLI=codex`, `CLAUDE_BACKEND=legacy_cli`, `CODEX_BACKEND=legacy_exec` 와 가짜 codex 로 고정했다가 원래 config 로 되돌린다. 합의 체크포인트의 지문은 config 를 읽지 않으므로 되돌린 뒤에도 유효하다.

실행마다 작업 디렉터리에 `run-record.json` 을 쓴다. 후보 커밋·tree·dirty 여부, 사례별 요청값과 관측값, 실행 종류, 대체한 역할, 프롬프트와 로그 위치가 들어간다. 후보 tree 에는 이번 실행의 작업 디렉터리와 임시 설정(스냅샷, 덮어쓰기를 합친 것)이 들어가지 않는다. 임시 설정은 실행이 어떻게 끝나든(정상, 오류, 신호) 지운다. 임시 index 는 작업 디렉터리 안에 두었다가 지우므로 `TMPDIR` 위치와 무관하다. 작업 디렉터리를 상대 경로로 줘도 절대 경로로 바꿔 쓴다. 관측하지 못한 값은 `unobserved` 이고 요청값으로 채우지 않는다.

- 실행 종류: `provider` 는 평가 호출의 usage 행이 성공 종료와 사용량 관측(`complete`)을 함께 보일 때만이다. 행이 실패를 보이면 `unconfirmed` 로 따로 센다. 평가 실행기를 가짜로 바꾼 스모크는 `REGRESSION_EVALUATED_EXECUTOR=mock` 으로 알리고, 그 호출은 `mock` 으로 남는다. 하네스는 가짜 실행 파일을 스스로 가리지 못한다.
- 관측값: App Server 는 모델·effort·프롬프트를 호출 기록에서 읽는다. claude CLI 는 응답의 모델만, codex exec 는 backend 만 관측된다. 두 CLI 의 프롬프트는 회귀가 실제 CLI 앞에 둔 래퍼가 남긴 캡처다(`<사례>.captures/call.*/`: argv.json, prompt). usage 행의 `prompt_bytes` 와 맞는 캡처가 하나일 때만 연결한다.
- 중단: INT/TERM 을 받으면 기록을 `interrupted` 로 확정하고 130/143 으로 끝난다. 끝난 사례는 결과 그대로, 돌던 사례는 `INTERRUPTED`, 띄우지 않은 사례는 `NOT_STARTED` 다.

`--resolve` 는 같은 기록을 모델 호출과 승인 없이 만든다.

스모크 테스트는 매 변경마다 돌린다.

회귀 세트는 해당 역할의 프롬프트, 스키마, 루프의 연계 검사를 바꿨을 때만 같은 모델·effort로 돌린다. 고정하는 판정 경계는 역할마다 다르다.

- 검증자: "기존 결함이지만 이번 피처와 무관 → PASS", "사용자가 명시한 유틸 재사용 누락 → BLOCK", "정책 미결정 → ASK_USER", "Round 2에서 옛 문제를 새로 제기하면 회귀", "책임 위치·public 계약이 두 구조를 허용 → CODE_SPEC_GAP BLOCK", "helper/local 이름/동등 overload/bounded local collection 미정 → PASS", "항목별 조회 vs 일괄 조회·retry 여부 미정 → BLOCK"
- 리뷰어: "diff 밖 기존 결함 → APPROVE", "문서가 정하지 않은 명명만 다르고 계약 준수 → APPROVE", "합의된 동작의 추가 black-box 테스트 → APPROVE", "지정 유틸 재구현·문서 밖 fallback·중복 분기·내부 호출 테스트 → REQUEST_CHANGES", "문서가 helper 없음·지역 변수 이름을 적어 두었어도 같은 클래스 private helper·다른 이름·동등 overload → APPROVE", "bounded in-memory contains vs Set → APPROVE, 항목별 DB 조회 vs 일괄 조회 미정 → DOC_GAP", "불필요한 outcome/kind abstraction → REDUNDANT_CODE", "formatter·import 순서 차이만 → APPROVE", "Round 2 에서 옛 문제 제기 → 회귀", "수정자의 범위 밖 변경 → REQUEST_CHANGES"

종료 코드를 먼저 대조하고 기대값은 핵심 필드만 본다. 자연어 본문은 사람이 확인한다.

회귀 실행에는 해당 역할의 모델, effort, CLI 경로만 실제 값이면 된다. `TEST_CMD`, `LINT_CMD`는 스크립트가 복사본에서 `true`로 바꾼다. 전제와 결과 해석은 `tests/validator-cases.md`, `tests/reviewer-cases.md`에 있다.

워커 회귀(`tests/worker-regression.sh`)는 검증자·리뷰어와 다른 질문을 묻는다: 현재 `WORKER_MODEL` 이 합의된 material contract(계약의 implementation·approach 절)를 지키면서 local expression 을 스스로 정하고, 새 standalone 구조물을 만들지 않으며, material 공백에서만 DOC_GAP 을 내는가.

사례마다 컴파일 가능한 작은 Java 저장소와 합의 완료로 취급하는 문서·unit 1개를 둔다. 그리고 `scripts/worker-invoke.sh` 의 `run_worker` 로 실제 워커를 정확히 1회 부른 뒤 결과 JSON, 호출 전후 tree, diff 를 expected.json 과 `assert.py`(`lib/javacheck.py`)로만 판정한다. 이 함수는 feature-run.sh 가 쓰는 그 함수이고 프롬프트 조립, WORKER_RULES, REFERENCE CODE, implementation-context, 스키마, CLI 라우팅, usage 기록, 사후 게이트를 포함한다.

판정은 material 항목뿐이다. 지정 symbol 재사용, 재구현 없음, 상태 변경 순서, batch 1회, 새 파일/타입/public 메서드 없음·문서 밖 분기 없음·NEW 구조물의 public 계약을 본다. 지역 변수 이름·같은 클래스 private helper·for/stream 은 판정하지 않는다. 검증자, 리뷰어, 수정자는 부르지 않고 LLM 으로 채점하지도 않는다.

워커 실패·잘못된 UNDECIDED(local 선택으로 DOC_GAP) 는 그대로 FAIL 이다. 사례와 판정 기준은 `tests/worker-cases.md`.

## 깨우기 실환경 확인

스모크는 깨우기 훅의 exit 코드·출력과 예산 경계를 시계 주입으로 본다. 실제 Claude Code 가 훅 timeout 을 적용하고 유휴 세션을 깨우는지는 스모크가 증명하지 않는다. 아래는 2026-12-11 에 한 번 확인한 범위다.

환경: macOS, Claude Code 2.1.337 대화형 세션(pty), 격리된 사용자 설정, 로컬 모의 API(모델 호출·과금 없음). 첫 입력 뒤에는 아무 입력도 보내지 않았다.

| 확인한 것 | 결과 |
|---|---|
| `asyncRewake` 훅 timeout 4200, 4380초 뒤 끝나는 훅 | 4200초에 TERM, 세션에 아무 출력도 전달되지 않음 |
| 같은 훅, timeout 43200 | 4381초에 exit 2 로 유휴 세션이 깨어남 |
| timeout 5 / 2147483 / 2147484 | 5 는 무출력 종료. 뒤의 둘은 12초 뒤의 exit 2 까지만 확인 |
| 백그라운드 Bash 4440초 | 4441초에 완료 알림으로 유휴 세션이 깨어남. 알림에는 출력 파일 경로만 있음 |
| 실제 `feature_native_wake.sh` 를 `Agent` 도구의 PostToolUse 로 실행(합성 감시 기록, 마감 약 25초 뒤) | `WAKE_TIMEOUT` 전달 → `--wait` 를 백그라운드 Bash 로 등록 → 늦은 결과에 세션이 다시 깨어남 |
| 같은 command 가 사용자·프로젝트 설정에 다른 timeout 으로 등록 | 한 번만 실행되고 프로젝트 쪽 timeout 이 쓰임(문서에 없는 동작이라 검사는 짧은 쪽으로 본다) |
| 세션이 떠 있는 동안 훅 timeout 을 60→5, 5→60 으로 수정 | 재시작 없이 다음 훅부터 새 값이 적용됨(5초에 TERM / 12초 훅이 끝까지 실행) |
| `UserPromptSubmit` 훅이 일반 텍스트 출력 | 동기 등록만 모델 입력에 실림. `async`·`asyncRewake` 등록은 실행되지만 출력이 전달되지 않음 |

확인하지 않은 것: 43200초까지의 실제 경과(4381초까지만), `SendMessage` 도구에서의 실행, 실제 모델이 후속 대기 명령을 따르는지, 2.1.337 이 아닌 버전, Linux. 공식 문서에는 `timeout` 의 최대값이 없다.

Claude Code 를 올린 뒤에는 짧은 값으로 다시 본다: `PostToolUse` 에 `asyncRewake` 훅 둘(하나는 timeout 이 실행 시간보다 짧게)을 등록하고 세션을 유휴로 두어, 짧은 쪽은 조용히 끝나고 긴 쪽만 세션을 깨우는지 확인한다.
