# 설계 근거와 신뢰성 장치

파이프라인이 이렇게 동작하는 이유와 주요 장치를 설명한다. 실행 계약의 원문은 [pipeline-contracts.md](../.claude/skills/feature/references/pipeline-contracts.md), 종료 사유별 절차는 [exit-states-resume.md](../.claude/skills/feature/references/exit-states-resume.md)이며, 이 문서와 다르면 그쪽이 기준이다.

## 계약을 세 절로 나누는 이유

계약은 `.agent-work/feature-contract.json` 정본(canonical JSON) 하나다. 오케스트레이터는 `request.txt`(요구 원문, 불변)와 TOON 초안 `contract-draft.toon`(템플릿 `templates/feature-contract.toon`)만 쓰고, 러너가 시작 때 검사·수용한다. 사용자 결정은 append-only 원장 `decisions.jsonl` 의 USER_DECISION 이고, 러너가 물은 질문의 답은 `--apply-decision`으로 적용하거나 `--record-decision`으로 기록한다. 계약의 자연어 값은 Concise English, 원문 인용은 그대로다.

- `request`, `design` 절: 왜·무엇을 만드는지(요구 수준). SRC(원문)·REQ(해석·NON_GOAL 제외)·amendments(요구 변경), DES(목표·API/데이터 계약, 에러, 동시성, 불변식)·AC(수용 기준)
- `implementation` 절(IMP·TST): 무엇을 코드로 바꾸는지를 material contract 수준으로 적는다. 변경·생성 파일과 그 연산(`changes`, 범위 projection 의 원천. 파일 삭제는 어느 역할도 할 수 없어 계약이 거부된다), 이름을 고정해야 하는 심볼과 시그니처, 입출력 의미, 호출 관계, 재사용할 기존 symbol, 제거·대체되는 기존 경로, 호출 순서(상태 변경 순서 포함), 테스트할 observable behavior, 완료 뒤 성립하는 구조. 신규 내부 메서드의 이름을 위임하는 기준은 [구현 계약 작성](../.claude/skills/feature/references/impl-docs.md)을 따른다.
- `approach` 절(DEC): implementation 을 실제 코드로 옮기는 방법 중 material decision 을 결정한 레코드. 구현 결정 단위로 REQUIRED/DELEGATED 표시.
  - REQUIRED 는 오직 material decision(외부 동작·API 계약, 호출자가 의존하는 인터페이스, 영속 데이터·정합성, transaction/lock/concurrency, 보안 경계, layer/객체의 책임 배치, REUSE/EXTEND vs 새 병렬 책임, sync/async, retry/fallback/cache/error semantics, 외부 호출 topology·횟수, 의미 있는 비용 특성, 새 production 구조물, 사용자·convention 이 직접 요구한 방식) 또는 사용자·convention 이 명시적으로 고정한 계약이다.
  - DELEGATED 는 그 계약 안의 local implementation expression(private helper 추출 여부, local 이름, intermediate 유무, if/switch, for/stream, 동등 overload, 작은 local collection 표현)이다. 워커가 이를 convention → material contract → 직접 범위의 기존 표현 → 관용 표현 → 가장 단순한 구현 순으로 정한다.
  - 참조 코드는 DEC 의 `evidence` 줄 범위로 인용해 러너가 워커 프롬프트에 직접 붙인다.
  - reference 가 고정하는 것은 책임 배치, 재사용 symbol, material control-flow, 상태 invariant 이고 local 이름, helper 개수, 줄 구조 같은 incidental expression 은 DEC 가 이유를 적지 않는 한 contract 가 아니다.
- `units` 절: 기능 단위 분할과 targeted test argv. 판정 예시는 `tests/solution-shape-cases.md`.

"무엇"만 적고 "어떻게"를 비워두면 워커가 제품·아키텍처 판단(책임 위치, 재사용 vs 병렬 구현, 호출 횟수, lock/retry 의미)을 스스로 한다. 그 뒤 어떤 단계도 그것을 결함으로 잡지 않는다. 반대로 helper, local 이름, iteration 까지 문서가 고정하면 검증자를 만족시키기 위한 불필요한 구조가 production 코드에 고착된다.

그래서 합의 문서는 코드 diff 를 사전에 고정하지 않고 material implementation contract 를 고정한다. 판정 문장: 두 구현이 request/design/conventions 를 모두 만족하고 외부 동작, 책임 배치, 재사용 경로, 상태 의미, 안전성, 의미 있는 비용 특성이 동일하다면, 서로 다른 diff 가 나온다는 사실만으로 문서 공백이 아니다(검증자 `CODE_SPEC_GAP` 은 material 구현 계약 하나가 열린 경우만).

워커는 그 계약 안에서 저장소 관례에 맞는 가장 단순한 local 표현을 선택하되 새 responsibility/abstraction(standalone class, interface, repository, service, converter, shared helper, state/result/context 타입)을 임의로 만들지 않는다. 공유 규칙을 찾는 읽기 범위와 그 규칙을 바꿀 수 있는 쓰기 범위는 독립적이다. 필수 결정이나 수정 경로가 빠지면 중복 구현으로 우회하지 않고 `DOC_GAP`으로 조정을 요청한다. 리뷰어는 material 계약·명시 convention 위반을 동작이 같아도 `CONTRACT_VIOLATION` 으로, 안전하게 제거할 수 있는 중복 구현이나 불필요한 새 standalone abstraction을 `REDUNDANT_CODE`로 잡는다. local 표현 차이는 문서에 적혀 있더라도 issue 로 만들지 않는다.

성공 기준은 "같은 문서 → 같은 제품/아키텍처/material contract → 각 워커가 저장소 관례 안에서 단순한 local 표현을 선택" 이다. "같은 문서 → 같은 AST" 는 기준으로 삼지 않는다. 모델별 profile·capability score 는 없다.

설계가 먼저 굳어야 구현 문서 재작성 낭비가 없다. 구현 문서 검증 단계에서 설계 변경이 필요해지면
검증자·디자이너가 임의로 바꾸지 못하고 "설계 재합의 필요"로 REJECT 기록을 남긴다.

## 동작 분기 계약

워커가 요구에 없는 방어 분기, fallback, 재시도, 타입별 if를 임의로 늘리는 문제는 스타일 규칙이나 정규식 게이트로는 잡히지 않는다. 대신 approach DEC 의 `control_flow` 에 허용된 결정점을 열거한다. 대상은 외부 동작이나 상태 변경 결과가 갈리는 함수다. 선택 사항이며 모든 함수에 쓰지 않는다.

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
- 리뷰어는 계약 밖 결정점만 issue 로 낸다(`UNDECLARED_BEHAVIOR`: 절이 없는 함수라도 요구에 없는 외부 동작을 추가했으면 해당, `REDUNDANT_CONTROL_FLOW`: 같은 조건·결과의 반복이나 도달 불가 분기, `CONTRACT_VIOLATION`: 열거된 분기 누락). 정상 대응하는 분기는 출력에서 뺀다.
- 검증자는 이미 합의된 동작이 절에서 빠졌는지만 본다. 새 예외 상황을 발굴해 추가하라고 요구하지 않는다.
- 워커가 보고한 `DOC_GAP` 중 이미 수용된 구현 계약의 정확한 인용은 선택을 요구하지 않는다. 러너가 같은 unit의 소유권과 전체 문구를 확인하고 체크포인트에 출처를 남긴다. 인용으로 계약·권한을 바꿀 수 없다. 나머지 미확정 항목과 `USER_DECISION`은 실제 답을 받아야 한다. 답 적용과 재개 조건은 [러너 절차](../.claude/skills/feature/references/exit-states-resume.md)에 있다.

테스트는 계약의 TST 가 명시한 동작 계약을 검증하는 것만 쓴다. 작성 순서는 강제하지 않는다.

다만 테스트 편의를 위한 운영 코드 변경, 내부 호출·private 상태만 검증하는 테스트, 커버리지 숫자 목적의 테스트는 리뷰어가 `TEST_CONTRACT_GAP` issue로 올린다. 이미 합의된 외부 동작을 검증하는 추가 black-box 테스트는 계약에 이름이 없어도 issue 가 아니다. 커버리지 % 게이트는 없다.

## 구현 단위(implementation unit) 직렬 실행

큰 feature 를 워커 한 번에 맡기면 후반부로 갈수록 conventions 가 밀린다. 기존 utility/predicate 재구현, `a == X || a == Y || a == Z` 나열, 불필요한 if/else, 기존 책임 배치와 다른 구현이 누적된다. 작은 기능 범위에서는 워커가 컨벤션을 잘 따르므로 설계는 feature 전체를 한 번만 합의하고 코드 작성만 unit 크기로 자른다. 워커 모델은 그대로 둔다.

- 계약의 `units` 절은 implementation·approach 절이 확정된 뒤 그 범위를 기능 단위(접수+담당자 지정 / 환불 요청+상태 조회 / …)로 자른 것이다.
  - 레이어(Repository/Service/Controller)로 나누지 않는다. 같은 파일을 여러 unit 이 순차 수정해도 된다.
  - impl 합의의 입력이라 바꾸면 impl PASS 가 무효가 된다.
  - 러너가 워커 진입 때 정본에서 projection `implementation-units.json`(unit 별 scope·argv)을 만들고 `implementation-units.lock.json` 으로 확정한다(손편집·lock 불일치는 사람에게). targeted test 는 argv 로 적는다(셸 문자열 불가).
- 러너는 배열 순서대로 직렬로만 돈다. 병렬, DAG, 우선순위, worker pool 은 넣지 않았다.
  - Feature 전체를 하나의 Worker 세션(claude 라우팅: 최초 `--session-id`, 이후 `--resume`; 저널 `worker-session.json` 이 cli·모델·effort·규칙 지문을 고정하고 실제 세션 ID 는 CLI 어댑터 원장이 관리한다. 불일치 시 자동 resume·자동 fresh 없이 중단)이 unit 턴으로 이어 간다.
  - 순서는 unit 턴마다 targeted test(다음 unit 이 깨진 코드 위에 쌓이지 않게 하는 장치, 실패 시 같은 세션에 unit 범위 수정 → 재테스트) → `units/<id>/done.json`.
  - unit 별 리뷰, 수정자, 설계는 없다. 컨벤션·설계 일치 판정은 모든 unit 뒤의 기존 전체 review 한 번이 맡는다.
  - 완료 판정은 unit JSON 해시만 보지 않는다. 러너는 unit 마다 계약 closure(unit 레코드에서 참조를 따라간 레코드·결속 사용자 결정은 `local.json`, 전역 입력은 `global.json`)를 최초 워커 호출 직전에 스냅샷하고(`units/<id>/contract/`), ① 완료 체크포인트를 건너뛰기 전 ② 과거 워커 결과로 테스트부터 재개하기 전 ③ `done.json` 확정 전 ④ review/verify/DONE 진입 전에 같은 지문을 대조한다.
  - 계약이 바뀐 unit 만 stale 이 되어 워커가 `[UNIT TURN]`(kind=FIRST\|RESUME, 러너 상태로 결정), `[CHANGED CONTRACT]`(레코드 ID·필드 diff compact JSON, `units/<id>/changed-contract.diff`)를 받아 기존 구현을 다시 대조하고 targeted test 를 통과해야 새 `done.json` 이 생긴다.
  - 다른 unit 만 가진 레코드가 바뀌면 앞 unit 의 완료는 유지된다.
  - 전역 입력만 바뀐 경우처럼 영향 unit 을 코드가 정할 수 없으면 추가 LLM 분석 없이 `UNIT_CONTRACT_IMPACT_REQUIRED` 로 멈춘다.
  - unit scope 는 전체 범위의 부분집합이다. write-set 검사를 전체 범위·unit 범위 두 번 통과해야 한다(원복 없음).
  - 세션이 임계치(`WORKER_SESSION_ROTATE_INPUT_TOKENS`, 창 크기를 알면 `context_last_turn / context_window ≥ WORKER_SESSION_ROTATE_CONTEXT_RATIO`(기본 0.8), 모르면 고정 임계치 기본 1,000,000; 실측이 없으면 `input_per_turn` 근사를 쓰고 그 사실을 로그에 남긴다; claude·codex 모두)에 닿으면 unit 완료 직후에만 `worker-handoff.json`(스키마, 계약 지문, git tree 검증)을 거쳐 fresh 세대로 교체한다. 논리적 워커는 하나, 물리적 CLI 세션만 결정론적으로 바뀐다.

워커 세션 교체 기준은 backend 마다 다르다(판단은 unit 완료 직후와 모든 unit 완료 뒤 후속 워커 호출 직전, 모델 호출 0회).

- claude CLI·codex 워커: 종전 그대로다. 그 unit 에서 이 실행이 부른 마지막 워커 호출 한 행의 `context_last_turn`(없으면 `input_per_turn` 근사)을 비율·고정 임계치와 비교한다.
- native Agent 워커: 그 unit, 현재 세대, 현재 Agent 의 모든 워커 호출 행의 `context_peak`(호출 안 본 모델 호출 컨텍스트의 최대값, 없으면 `context_last_turn`)을 본다.
  - 어느 행이든 비율(창 크기를 알 때, native 런타임은 노출하지 않는다), 고정 임계치(`WORKER_SESSION_ROTATE_INPUT_TOKENS`), native 절대 상한(`WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS`) 중 하나를 충족하면 다음 unit 부터 새 Agent 로 교체한다.
  - 앞선 호출(예: test-fix 전 워커 턴)이 초과했다가 마지막 호출에서 줄어도 증거가 남는다.
  - 관측값이 하나도 없으면 판단을 보류하고 세션을 유지하며, 마지막 unit 뒤에는 그 자리에서 교체하지 않는다(아래 후속 경계에서 다시 본다).
- 후속 경계: 모든 unit 이 끝난 뒤 verify-fix, check-fix, review-gap 워커 호출 직전에 같은 기준을 다시 본다(native 는 마지막 unit 의 행과 unit 밖 행, claude CLI·codex 는 마지막 워커 호출 행). 그 지점의 기존 게이트가 결속한 tree(승인 지문, doc-gap 체크포인트, unit 완료, 수정자, 이전 수정 턴의 after tree)가 현재와 같을 때만 교체하고(`worker-handoff.json` version 2), 아니면 사유를 로그에 남기고 세션을 유지한다. 새 세대의 첫 후속 호출은 구현 문맥 전문을 받는다.
- `WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS`: native 워커 전용 절대 상한, 기본 240000(교체는 unit 경계에서만 일어나므로 다음 unit 이 자랄 여유를 남기고 요청마다 다시 읽는 캐시 컨텍스트를 줄이는 값. 실측 최적값은 아니고 [비용 비교 실험](experiments/worker-rotation-cost.md)으로 확인한다). 0 은 이 상한만 끈다(고정 임계치·비율은 그대로, 전체 비활성은 `WORKER_SESSION_ROTATE_INPUT_TOKENS=0`). `config.sh` 에 이 줄이 없어도 200000 이고, 0 이상의 정수가 아니면 워커 호출 전에 `env_error` 로 멈춘다.
- 비용 기반 교체(선택): `WORKER_SESSION_ROTATE_POLICY` 는 `threshold`(기본, 위 규칙만, 종전 동작) / `cost`.
  - `cost` 는 위 규칙의 결과가 '유지'인 같은 경계(위 판단·재평가·후속 경계, 같은 게이트 뒤)에서만 관측값으로 한 번 더 비교한다(모델·LLM 호출 없음). 위 규칙이 교체하면 비용은 보지 않는다.
  - C = 현재 세대의 마지막 컨텍스트, F = 세대들의 첫 요청 컨텍스트(native 행의 `context_first_turn`), E = 세대별 첫 완료 unit 의 재탐색 증가분, R = 남은 unit × 완료 unit 당 워커 호출 수, 단가 = 관측 모델의 Claude 가격표 캐시 읽기와 관측한 5분/1시간 분할의 캐시 쓰기 실효 단가.
  - 새 세션은 상한(F_max + E_max), 남은 호출은 하한(R_min)으로 잡아 `R_min × (C − F_max − E_max) × 읽기 > (F_max + E_max) × (쓰기 − 읽기) × (1 + WORKER_SESSION_ROTATE_COST_MARGIN, 기본 0.5)` 이고 현재 세대 호출이 `WORKER_SESSION_ROTATE_MIN_CALLS`(기본 3) 이상일 때만 교체한다.
  - 값이 하나라도 없으면(가격표에 없는 모델, 분할 미관측, codex/CLI 워커처럼 세대·F 가 없는 행 포함) 유지한다.
  - 판단마다 `.agent-work/worker-rotation-decisions.jsonl` 에 입력, 범위, 가정, 유지/교체 추정, 결과가 남고, 비용 교체는 rotations 에 `reasons: ["cost"]`, `cost_decision` 으로 기록된다. 실제 다음 세대 비용은 보고서의 `by_worker_generation` 으로 본다.
  - 세 설정은 워커 계약 지문에 들어가지 않아 바꿔도 진행 중 세션이 끊기지 않고, 형식이 틀리면 워커 호출 전에 `env_error` 다.
  - 추정값으로 판단하므로 실제 비용은 줄지 않을 수 있다.
- 경계 재평가: unit 완료(done.json)와 경계 판단 사이에 러너가 중단되면, 다음 unit 을 시작할 때(그 unit 에서 세션이 아직 쓰이지 않았을 때) 직전 unit 의 증거로 같은 판단을 다시 한다. 기존 세션 전제(계약 지문, 그리고 요청 발행과 같은 native 원장 검사: 형식, 모델, effort, project_root, agent 정의 해시, 부모 세션)를 먼저 검증하고(원장을 은퇴시키는 교체 직전에도 같은 검사를 한다), 이관 기준 tree 는 직전 unit 완료 시점에 기록된 것(`units/<id>/done-tree.json`, 없으면 저널의 완료 기록)만 쓴다. 둘 다 없으면 교체하지 않는다.
- native 교체는 `worker-session.json` 의 `rotations` 배열에 기록된다(세대, unit, Agent, 충족 사유, 임계치, 관측값, 경계 종류, 설정 출처 `thresholds_source`). claude CLI·codex 교체는 기록하지 않는다. 세 교체 설정의 출처(env/config/default)와 읽은 config.sh 경로는 교체 로그에도 남는다.
- **워커·리뷰어 고정 블록의 전달(수용된 전달 기록)**: `core_rules.md`·`conventions.md`·`WORKER_SKILLS`·역할 고정 지시(`prompts/role-rules/<템플릿>`)·참조 코드·검사 계획(리뷰어는 계약 payload·conventions·고정 지시·참조 코드)은 블록마다 kind·key·렌더링 바이트 SHA-256 으로 기록한다(`scripts/lib/state/delivery-record.sh` — 워커 `.agent-work/worker-delivered.json`, 리뷰어 `reviews/impl-attempt-NN/reference-delivered.json`).
  - 생략은 기록의 세션 ID·마지막 수용 호출·런타임·(워커) 세대가 지금 확정된 세션과 같고 그 호출의 압축 관측이 `false` 일 때, 같은 sha 의 작업 영역 사본(`.agent-work/delivered/<sha12>.txt`)이 있을 때만이다. 생략한 블록은 kind·key·sha·사본 경로 안내로 대신한다. 참조 코드 블록도 그 사본 경로를 안내한다(복구 경로와 사본 검사 대상이 같다. 참조 원문 보관 파일 `reference-code/` 는 사본이 아니다).
  - 전문으로 실은 블록은 사본을 매번 다시 쓴다. 사본이 없거나 바뀌어 전문으로 다시 실은 블록은 사본이 복원되어, 그 호출이 수용되면 다음 호출에서 다시 생략된다.
  - 기록은 필수 필드·자료형까지 검증하고, 틀리면 없는 기록(전문)으로 다룬다. 수용 갱신이 실패해도 경고만 남기고 세션 수용·저널 동기화는 계속한다. 그 세션의 다음 호출은 기록의 호출이 원장의 마지막 수용 호출과 달라 전문이다.
  - 새 unit·새 리뷰 round·러너 재실행은 판단 입력이 아니다. fresh 세션·다른 세대·압축 true/unknown(claude CLI·codex exec 는 압축 없음을 증명하지 못해 항상 unknown)·기록 없음·손상·불일치면 전문이다. 바뀐 블록은 대체 머리말과 전문, 사라진 규칙 블록은 철회 줄로 한 번 알린다.
  - 기록은 호출 전(calls)과 세션 수용 뒤(sessions)에만 쓴다. native 재실행 pass 는 발행 때 요청 pre-state 에 저장한 계획을 쓰고 다시 정하지 않는다(기록이 그 사이 사라져도 같다). 생략한 블록의 사본 상태는 입력 지문에 들어가, 그 사이 사본이 없어지거나 바뀌었으면 `NATIVE_STALE_REQUEST` 로 불수용한다.
  - 현재 unit 계약·scope·사용자 결정·변경 계약·필수 불변식 문단은 매 호출 전문이다. 문맥(same/delta/full)·참조·검사 계획도 같은 기록(세션 항목의 extras·블록)으로 정한다 — 프로세스 메모리는 판단 입력이 아니다.
  - 전달은 프롬프트 본문일 뿐이다. 세션, 저널, handoff, 계약 지문, Shell 게이트의 의미는 바뀌지 않는다(규칙 변경은 기존 `WORKER_SESSION_MISMATCH`/`UNIT_CONTRACT_IMPACT_REQUIRED` 게이트가 그대로 멈춘다). 어떤 게이트도 전달 기록을 읽지 않는다.
  - 전달 범위는 `live.log` 의 `워커 규칙 전달 …` 줄과 usage 행의 `delivery.blocks`(블록별 full·omitted·changed·removed 와 bytes — 토큰이 아니다)로 확인한다.
- **완료 unit 사슬**: 다시 실행해야 하는 unit 뒤에 완료 체크포인트가 있는 unit 이 있으면 워커를 부르기 전에 `UNIT_CHECKPOINT_CHAIN_STALE` 로 멈춘다. 뒤 unit 은 앞 unit 의 옛 결과 위에 작성됐고 그 코드가 worktree 에 남아 있으므로, 뒤 unit 의 계약이 그대로여도 그대로 재사용하지 않는다. 자동 원복이나 승인 없는 재실행은 없다.
- **사슬 복구**: 사용자가 승인한 계획 하나가 한 세대다. 세대마다 활성 → 완료, 또는 활성 → 재계획 필요 → 후속 세대나 해제로 끝난다. 상태마다의 명령과 다음 상태는 [exit-states-resume.md](../.claude/skills/feature/references/exit-states-resume.md)의 `UNIT_CHECKPOINT_CHAIN_STALE` 절에 있다.
  - 완료를 재사용하는 근거는 패치 모양이 아니라 계보다. 뒤 unit 이 같은 줄을 고치면 역적용은 실패하고, 우연히 역적용되는 변경도 있어 둘 다 증거가 되지 않는다. 그래서 봉인된 tree id 가 끊김 없이 이어지는지를 보고, 그 뒤 현재 tree 에서 검사를 실제로 돌린다.
  - 결과를 "재실행할 수 있다", "검사가 답을 못 냈다", "기록을 믿을 수 없다", "권한을 다 썼다"로 나눈다. 종전에는 이것들이 한 정지로 합쳐져 다음 행동을 알 수 없었다. 불확실한 결과를 재실행으로 낮추지 않는다.
  - 후속 세대는 이미 쓴 시도를 이어받고 새로 승인한 만큼만 부른다. 세대를 바꿔 한도를 되살리는 자동 순환을 막기 위해서다.
  - 조회와 실행이 같은 판정 함수를 쓴다. 조회가 실행하지 않을 행동을 보이지 않게 하기 위해서다.
- **재결속**: 결속은 원래 바뀌지 않지만, 런타임 결함 때문에 멈춘 피처는 고친 버전이 있어야 이어 갈 수 있다. 그래서 피처 하나를 승인받아 옮기는 경로만 둔다. 대상 버전이 기록을 변환 없이 읽을 수 있어야 하고, 권위 파일은 전후 해시로 대조한다. 중단되면 되돌리지 않고 같은 저널로 끝까지 간다. 되돌리면 옛 버전이 새 기록을 읽을 수 있기 때문이다.
- **참조 코드 전달**: `[REFERENCE CODE]` 블록은 그 세션에 전달된 것이 확인된 블록(key·sha 가 같은 것)만 생략한다. 러너 재실행 뒤 첫 턴, 세대 교체, 컨텍스트 압축이 관측된 다음 턴에는 전부 다시 싣는다. 리뷰어도 같은 attempt 세션의 Round 2 이상에서, 세션 ID 가 같고 압축이 없었음이 확인될 때만 같은 지문의 블록을 생략한다.
- 재실행은 첫 미완료 unit 부터(완료 체크포인트 + spec 지문 대조). 모든 unit 완료 후 기존 전체 review 와 verify(TEST_CMD/LINT_CMD)를 그대로 수행한다. unit gate 는 조기 품질 장치이고 최종 승인은 이 전체 review 가 한다.

### 완료한 unit의 재확인

한 게이트에서 완료한 unit을 여러 개 확인할 때 `closure --checkpoint-specs`가 정본과 결정 원장을 한 번 읽어 각 unit의 local 지문과 공통 global 지문을 만든다. spec 해시는 기존 `jq -Sc`의 줄 끝 LF까지 같은 바이트를 사용한다. 순서·소유·버전·통과 상태·재실행 의무까지 일치하는 구간만 사용한다. 이전 런타임, 복구 기록, drift, 불완전한 증거는 기존 개별 판정을 따른다.

검사 결과는 그 읽기 구간에서만 유효하다. 별도 명령·모델·검사·상태 변경을 넘어 보관하지 않는다. 설정된 Unit 정적 검사의 유효성 판정, 승인 지문 대조와 변경 뒤 재리뷰는 그대로 수행한다.

## 신뢰성 장치

- **수렴 강제**: PASS/APPROVE는 스키마 검증된 JSON 파일로만 인정. 이슈 0건과 동시일 때만 통과
  (판정과 이슈 목록이 모순이면 스크립트가 거부). 동일 이슈가 내용 변화 없이 2라운드 반복되면 교착으로
  판정하고 멈춘다.
- **검증자의 BLOCK 조건**: BLOCK은 입장 조건(요구·결정·계약 위반, 근거 제시, 명시 계약과 다른 결과·보안·영속 데이터·구현 불가 영향, 이번 변경이 만들거나 활성화, 지금 결정 없이는 진행 불가, 정확한 위치)을 모두 만족할 때만 등록된다.
  - 검증자는 최소 불변식만 요구하고 클래스, 어노테이션, SQL을 처방하지 않는다.
  - 기존 결함은 이번 피처가 악화시킬 때만 막는다.
  - 파이프라인 운영(git 기준선, 지문, 테스트 순서)은 러너가 책임지므로 문서 blocking 사유로 삼지 않는다.
- **BLOCK 근거 검사**: blocker마다 증거 유형(`DIRECT_MISMATCH` 문서 대조 / `REACHABLE_FAILURE` 실행 경로 / `UNDECIDED_CHOICE` 순수 정책 미결정)에 맞는 필드가 있어야 하고 사용하지 않는 필드는 비어 있어야 한다. `consensus-loop.sh`가 조건부 필수, 상호 배제, id 유일성을 검사하고 어긋나면 검증자 응답 오류로 중단한다.
- **합의 Round 2 (종결 검토)**: Round 1은 입장 조건을 만족하는 문제를 전부 낸다. Round 2부터는 직전 이슈의 해결 여부와 직전 수정이 만든 직접 회귀만 다룬다. 러너는 blocker의 `origin`(UNRESOLVED_PREVIOUS / REVISION_REGRESSION / NEWLY_EXPOSED_BY_REVISION)과 연계 필드(직전 이슈 id, 스냅샷 대비 실제 바뀐 문서)를 대조한다. "라운드당 N건" 같은 페이지네이션은 없다.
- **ASK_USER 분리**: 문서 재작성으로 풀리지 않는 문제(허용 범위 밖 공용 컴포넌트 수정, 제품 정책 선택)는 디자이너를 거치지 않고 `user_question`, `options`를 그대로 사용자에게 전달한다.
- **합의 에스컬레이션의 사용자 결정**: `ASK_USER`, `DEADLOCK`, `MAX_ROUNDS` 로 멈추면 합의 루프가 마지막 실제 리뷰(경로, 내용 해시, blocker 사본)와 발생 시점 지문을 `user-escalation-resume-<target>.json`(`WAITING_USER`)에 남긴다.
  - 사용자가 그 리뷰의 모든 blocker 에 `link{kind:ESCALATION}` USER_DECISION 답(`--apply-decision` 또는 `--record-decision` 으로 기록한다. 선택·수용·기각 모두 같은 형식, 발생 뒤 append 한 줄만 인정, 빈 답·`<답>` 플레이스홀더·다른 scope·다른 key·그 blocker 와 다른 질문 문구 불가)을 달면(`ASK_USER` 는 선택을 그 단계 절에도 반영해야 한다. 절이 발생 시점과 같으면 수리되지 않는다) 재실행은 `USER_RESOLVED` 로 수리하고 같은 단계의 검증자·디자이너를 다시 부르지 않는다. 검증자가 사용자 결정을 다시 심판하지 않는다.
  - `USER_RESOLVED` 는 검증자 `PASS` 가 아니다: `consensus-<target>.json` 은 PASS 가 되지 않고 리뷰 JSON 의 BLOCK 도 그대로이며, 다음 단계의 게이트(design 수리 뒤 impl 합의, 코드 리뷰, verify)는 그대로 돈다.
  - 우회는 좁다. 대기 중 request 절, conventions, (impl) design 절, 범위(changes·units)·원장 기존 줄이 바뀌었거나 계약 버전이 달라졌으면, 또는 수리 뒤 계약·결정을 또 바꿨으면 체크포인트는 `SUPERSEDED` 가 되고 Round 1 부터 재합의한다.
  - impl 을 사용자 수리로 통과한 뒤 워커·리뷰어가 DOC_GAP 을 내면 기존 `doc-gap-resume.json` 경로가 그 수리를 밑바탕(`base_kind=USER_RESOLVED`)으로 이어받는다.
- **디자이너의 판정**: blocking issue를 5단계(요구 근거, 이번 변경 관련, 도달 가능한 경로, 지금 결정 필요, 불변식만 요구)로 판정해 REJECT한다. ACCEPT해도 위반된 불변식만 문서에 반영한다.
- **검증자의 문서 대조**: 문서의 사실 주장("X 는 변경 불필요", "기존 구현 없음")은 확인 대상이다. 검증자는 ① 적용되는 `conventions.md` 명시 규칙과의 직접 충돌(동작이 같아도 BLOCK) ② 요구, 확정 결정, 기존 필수 계약에 근거 없는 새 제품 동작 ③ 변경 대상 함수·쿼리·서비스의 호출 경로 ④ 새 responsibility boundary 의 탐색 근거를 독립적으로 확인한다.
  - 탐색은 이번 계약의 구체적 주장을 확인하는 데 필요한 만큼(생산자→소비자, 호출 관계, 상태 전달, 관련 테스트·검사 정책) 따라가고, 그 주장이 확인되거나 반박되면 멈춘다. 저장소 전수 감사나 새 요구 발굴이 아니며, 읽은 파일이 수정 범위가 되지도 않는다. 확정적인 계약 위반만 막는다. 필수 파생 기술 변경·helper/지역 변수 같은 표현 차이·스타일 선호는 대상이 아니다.
  - 같은 세 가지(요구 출처, 컨벤션 대조, 실제 코드 경로)를 오케스트레이터도 material decision 에 한해 문서 작성 전에 확인한다(SKILL.md Phase 0 4번).
- **검증 계약 버전**: 검증자 프롬프트, 스키마, 러너 검사 중 하나라도 바꾸면 `scripts/lib/runtime.sh`의 `VALIDATOR_CONTRACT_VERSION`을 올린다. 러너가 다른 버전의 이전 PASS를 자동 무효화하므로 `--new` 없이 재실행하면 된다.
- **리뷰어의 issue 조건**: issue 는 다음 입장 조건을 모두 만족할 때만 등록된다. 이번 diff 가 만든 문제, 아홉 category 중 하나, 증거 유형에 맞는 근거, verify 전에 반드시 해결(`UNDECIDED_APPROACH` 는 동작이 맞아도 예외), 기존 결함·장래 개선이 아님, 정확한 위치다.
  - 명명, 포맷, 선호 리팩터링, 정상 대응 분기, `delegated_choices` 보고 누락은 issue 가 아니다.
  - `required_outcome` 은 결과만 적고 기법을 처방하지 않는다.
  - `impl-review-loop.sh` 가 증거 필드(`DIRECT_MISMATCH` / `REACHABLE_FAILURE` / `SEMANTIC_REDUNDANCY`), action 별 필드(`FIX_CODE` / `DOC_GAP`, `DOC_GAP` 에는 `user_question` 과 둘 이상의 `options` 가 필수이고 `FIX_CODE` 에서는 둘 다 빈 값이다), id 유일성, Round 2 `origin`(UNRESOLVED_PREVIOUS / FIX_REGRESSION / NEWLY_EXPOSED_BY_FIX)과 참조 대상(직전 이슈 id, 수정 diff 에 실제로 바뀐 파일)을 강제한다.
  - 리뷰 diff 의 비교 기준은 HEAD 대신 기준선 tree(`worker-baseline.tree`)다. 이 tree 는 러너가 워커 진입 직전에 기록하므로 피처 이전의 미커밋 변경은 이번 작업으로 취급되지 않는다.
  - 수정 diff 는 라운드마다 작업 트리를 git tree 객체로 찍어 정확히 잘라낸다.
- **리뷰 Round 2 (종결 검토)**: 직전 이슈의 해결 여부와 수정자가 만든 직접 회귀만 다룬다.
  - 동일 이슈가 내용 변화 없이 반복되면 두 번째 수정자를 부르지 않고 `DEADLOCK` 으로 멈춘다(사용자 리뷰 결정 `REVIEW_ESCALATION`).
  - `DOC_GAP` 은 수정자와 impl 재합의를 거치지 않는다. 사용자 결정을 받은 뒤 review-gap 워커가 구현하고 다시 리뷰한다.
  - 리뷰어에게 주는 지시(프롬프트·스키마)가 바뀌면 `scripts/lib/runtime.sh`의 `REVIEWER_CONTRACT_VERSION`을, 지시는 그대로이고 루프 검사기만 고쳤으면 `REVIEW_CHECKER_VERSION`을 올린다. 검사기 버전이 바뀌면 저장된 무효 출력뿐 아니라 승인 캐시(`review-impl.json` 의 `checker_version`)도 그대로 재사용되지 않고 새 검사기로 로컬 재검증(모델 0회)된 뒤에만 쓰이며, 무효로 판정되면 새 attempt 로 리뷰한다.
  - 승인 캐시는 작업 트리 지문뿐 아니라 승인 당시 리뷰어가 읽은 계약 문서 지문(`contract_docs_sha256`: 계약 정본 canonical + 원장 USER_DECISION + worktree `conventions.md` 내용, 없으면 `ABSENT`)에도 묶인다. 코드가 그대로여도 계약이나 컨벤션이 바뀌면(재합의, 컨벤션 생성·삭제 포함) 과거 APPROVE 를 재사용하지 않고 새 attempt 로 리뷰한다(DISPOSITION 줄만 늘어난 것은 영향 없음, 옛 포맷(`REVIEW_CHECKPOINT_VERSION` 3 이하) 체크포인트는 재리뷰).
  - 리뷰 출력은 스키마 파일 전체(required, enum, minItems, minLength, 정의되지 않은 필드)로 먼저 검사한다.
- **리뷰 결정 보호**: 구현 리뷰의 `DEADLOCK`/`MAX_ROUNDS` 에 대한 사용자 결정은 계약 원장과 분리된 `review-resolutions.jsonl` 에 남는다.
  - 대기 기록 `review-escalation-resume.json` 을 읽을 수 없으면 `REVIEW_ESCALATION_CORRUPT` 로 멈춘다. 대기가 없는 것으로 보고 새 유료 리뷰를 시작하지 않으며 `--new-review-attempt` 도 받지 않는다.
  - 결정으로 이어진 attempt 가 코드 변경으로 끝나 새 attempt 가 열리면 그 결정을 참고 이력(`review-resolution-carry.json`)으로 승계한다. 리뷰어는 이력을 받되 지금의 코드와 계약으로 독립 판정한다. 결정이 자동으로 다시 적용되지는 않는다.
- **unit 범위 확장**: unit 워커의 gap 을 해결하려면 그 unit 범위 밖 파일이 필요한 경우, 사용자가 확인한 정확한 파일만 검증자·디자이너·impl 재합의 없이 더할 수 있다.
  - 승인 목록은 USER_DECISION 의 `scope_extension` 에 남기고, 같은 목록을 `.agent-work/doc-gap-scope-extension.json` 요청으로 낸다. 러너가 검증해 projection 에 경로를 추가하고 그 unit 부터 잇는다.
  - 기존 경로 제거, unit 순서·분할·테스트 변경, 하네스 게이트·conventions·검사 정책 파일의 추가는 거부한다(`DOC_GAP_SCOPE_EXTENSION_INVALID`). 더하려는 파일에 이 피처가 만들지 않은 변경이 있으면 적용하지 않는다(`DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE`).
- **native 결과 수용**: 검증자·워커·리뷰어의 `SubagentHandback` 은 메시지가 JSON 객체 하나로 파싱되는지 전달 전에 검사하고, 아니면 거부해 같은 턴에 다시 보내게 한다. 디자이너·수정자의 자유 형식 보고는 이 검사 대상이 아니다.
  - `SubagentStop` 은 턴 종료일 뿐이다. 보고가 `SubagentHandback` 이 아니고 그 Agent 가 띄운 백그라운드 명령이 끝나지 않았거나, 끝난 뒤의 새 보고가 없으면 결과로 받지 않고 기다린다.
- **수정자의 범위**: `FIX_CODE` 이슈의 required_outcome 만 구현하고 새 문제를 찾거나 무관한 리팩터링을 하지 않는다.
  - 잘못된 이슈는 코드 대신 러너가 준 라운드별 disposition 파일에 REJECT 로 남긴다(러너가 검증해 원장에 DISPOSITION 으로 붙인다).
  - `OUT_OF_SCOPE_CHANGE` 는 수정자에게 가지 않는다. 범위 밖 변경은 자동 원복하지 않고 현재 상태를 보존한 채 러너가 `FOREIGN_WORKTREE_CHANGE` 로 사용자에게 반환한다. 되돌릴지 보존할지는 사용자가 결정한다. 같은 working tree 의 다른 세션 변경일 수 있고 `pre_bash_guard` 가 `git restore`/`checkout --`/`reset --hard` 를 차단한다.
  - 워커·수정자는 git index 조작(add/reset/stash/restore --staged)이 금지된다. codex 훅의 정규식에 더해 러너·루프가 호출 전후 index 지문(`git ls-files --stage`)을 비교해 바뀌었으면 자동 복구 없이 중단한다(결과 기준 차단).
  - 관련 테스트만 필터로 돌리고 전체 스위트는 verify 단계가 한 번 돌린다.
- **승인 독립성**: 리뷰 세션(`reviewer`)과 수정 세션(`fixer`)은 절대 합치지 않는다.
  마지막 APPROVE 이후 코드가 한 줄이라도 바뀌면 재리뷰 없이 파이프라인을 끝내지 않는다.
- **판정 격리**: 합의 루프는 사실과 계약만 공유하고 판단 과정은 넘기지 않는다.
  - 검증자는 호출마다 fresh 세션이고, 수정 뒤 종결 검증자가 받는 것은 직전 blocker 의 구조화된 주장·증거(`reviews/prev-blockers-*.json`: 증거 위치·reachable_scenario·impact·최소 불변식, 자유 서술 `why_blocks_now` 제외)와 실제 계약 diff(레코드 ID·필드)뿐이다.
  - 검증자는 원장 원본도 받지 않는다. 러너가 그 단계 scope 의 USER_DECISION 만 추린 `[USER_DECISIONS]` 블록을 준다.
  - 디자이너의 ACCEPT/REJECT 사유는 검증자에게 전달되지 않으므로, 디자이너가 REJECT 한 이슈를 검증자가 독립적으로 다시 성립한다고 보면 DEADLOCK 으로 사용자에게 간다.
  - 디자이너는 blocker 의 구조화된 필드만 받고(`reviews/designer-input-*.json`) 세션은 stage 단위로 이어간다.
- **설계 모호성**: 추측하지 않고 사용자에게 묻는다. 질문/답변은 원장 `decisions.jsonl` 에
  USER_DECISION(`scope` design|impl, `question`, `answer`) 한 줄로 append 되어(러너가 물은 질문이면 답 기록 모듈이 질문 원문으로 만든다) 디자이너·수정자 처분(DISPOSITION, 러너가 붙인다)과 구분 추적된다.
  - scope 는 그 결정이 처음 영향을 주는 단계로 정한다(질문이 발생한 단계와 무관). 요구·외부 동작·design 절에 영향을 주면 어느 단계에서 나왔어도 `design`, 합의된 설계는 그대로이고 구현 수단(implementation, approach, units 절, 범위)에만 영향을 주면 `impl`.
  - 늦게 나온 제품 요구는 request.txt 를 고치지 않고 초안의 `request.amendments` 에 AMD 로 append 하고(원문 보존, 어느 옛 규칙을 어느 범위에서 대체하는지 명시) scope=design 결정으로 기록한다. 검증자는 이 두 근거가 함께 있을 때만, 그 범위에서만 뒤 요구를 기준으로 읽는다.
- **사용자 결정의 의존성 범위**: design PASS 지문은 `scope=design` 결정만, impl PASS 지문은 `scope=design`+`scope=impl` 결정을 본다.
  - impl 합의 중 사용자가 검증자 요구를 기각해도 design PASS 는 그대로 재사용되고, impl 도 그 에스컬레이션의 모든 blocker 에 ESCALATION link 답이 있으면 재검증 없이 워커로 간다(위 "합의 에스컬레이션의 사용자 결정").
  - 에스컬레이션과 무관하게 추가한 `scope=impl` 결정은 기존처럼 impl 만 재검증시킨다(design 검증자 0회).
  - `scope=design` 결정은 design PASS 와 impl upstream 지문을 함께 깨서 정상 design → impl 재합의를 거친다. 옛 `doc-gap-resume.json` 으로 건너뛰지 않는다.
  - 검증자에게 주는 결정 블록(`[USER_DECISIONS]`)과 지문은 같은 계약 명령의 출력이라 서로 어긋나지 않는다.
  - 두 지문 모두 worktree `conventions.md` 내용을 포함하므로(없으면 고정 부재 표지) conventions 가 바뀌면 design·impl PASS 가 함께 무효화된다. request·design 절 변경은 기존처럼 design 부터 다시 돈다.
  - 지문은 canonical 레코드에서 계산하므로 TOON 표현, key 순서, stage 상승, DISPOSITION 추가로는 바뀌지 않는다.
  - 원장의 기록된 앞부분이 바뀌면 `DECISION_JOURNAL_TAMPERED`, 잘못된 새 줄은 `DECISION_JOURNAL_INVALID` 로 LLM 호출 전에 멈춘다. 지문 의미가 바뀌면 `CONSENSUS_CHECKPOINT_VERSION` 을 올린다.
- **워커 하위 Agent·백그라운드 차단(SH 강제)**: `run_edit_role` 이 `role=WORKER` 호출에만 claude `--disallowedTools "Agent,ScheduleWakeup"` + child 전용 환경변수(`CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`, `CLAUDE_CODE_DISABLE_AGENT_VIEW=1`), codex `exec`/`exec resume` 양쪽에 `-c 'agents.enabled=false'` 를 배열로 붙인다.
  - Codex App Server backend 에서는 그 워커 호출의 `codex app-server` 자식 프로세스 인자에만 `agents.enabled=false`·`features.multi_agent_v2=false`·`features.multi_agent=false` 가 들어가고(호출마다 프로세스가 따로라 다른 역할에 새지 않는다), 런타임이 그 프로세스의 유효 설정으로 적용을 확인하지 못하면 turn 을 보내지 않는다(`SendMessage` 는 막지 않음, 다른 역할·전역 codex 설정 불변, CLI 가 거부하면 그 호출은 실패, 제한 없는 재실행 없음).
  - claude 워커의 stream-json 은 `result` 이벤트가 정확히 하나일 때만 수용하고, 워커 세션 확정은 CLI rc 와 무관하게 결과 검증(`worker_result_valid`) 뒤 `role_session_accept` 에서만 한다(무효 첫 턴의 대화는 잇지 않음).
  - unit 미결정을 사용자가 해결하면 재개 프롬프트의 `[RESOLVED GAPS]` 에 ID, 질문, 답이 들어가고, 같은 ID·질문을 다시 내면 `RESOLVED_GAP_REPEATED` 로 멈춘다(자동 재시도 없음).
- **역할 권한**: 검증자와 리뷰어는 읽기 전용이다(codex `--sandbox read-only` / claude `--tools Read,Grep,Glob`). 디자이너, 워커, 수정자는 편집 권한으로 돈다(codex `--sandbox workspace-write` / claude `acceptEdits`).
- **커밋 통제**: 워커는 커밋·푸시 불가(claude 훅 + codex 훅 이중 차단). 커밋은 사용자가 요청했을 때만
  오케스트레이터가 1회용 `ALLOW_COMMIT` 플래그를 만들고 수정자에게 위임한다. 푸시는 별도 지시와 `ALLOW_PUSH` 가 필요하고, 두 플래그는 이 프로젝트 저장소(피처 worktree 포함)의 커밋·푸시에만 쓰인다.
- **토큰 절약**: 역할별 세션 재사용(claude `--session-id`/`--resume`, codex 는 원장의 thread id 로 `thread/resume`, legacy_exec 는 `exec resume`)으로 라운드 간 저장소 재탐색을 없애고
  프롬프트 캐시를 살린다. 사용량은 `usage.jsonl`에 CLI invocation 한 번당 행 1개로 기록한다([사용량 기록](telemetry.md)).
- **역할별 규칙 전달**: 필수 `core_rules.md`는 워커에게만 주입하고 선택 `conventions.md`는 디자이너, 검증자, 워커, 리뷰어, 수정자 모두에게 주입.
- **실시간 관찰**: 두 루프의 판정, 상세 이슈, 참고사항, 디자이너 반영 결정을 `.agent-work/live.log`에 누적. 러너가 `feature-live` 뷰어 창을 스스로 연다(이미 열려 있으면 `.agent-work/.feature-live.lock/viewer.pid` 로 감지해 다시 열지 않음). 오케스트레이터는 직접 실행하지 않는다. 수동 관찰은 절대 경로 `"$(git rev-parse --show-toplevel)/feature-live"`.
