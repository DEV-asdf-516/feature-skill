# 구현 계약 작성 (`IMPL_DOCS_MISSING`)

> feature 스킬 참조 문서(`SKILL.md` 에서 분리한 원문). 읽는 시점: `NEED_DOCS(IMPL_DOCS_MISSING)`·`CONTRACT_DRAFT_INVALID`·`CONTRACT_INVALID` 반환 직후, 그리고 계약 초안의 implementation·approach·units 절을 쓰거나 고치기 직전. 본문의 "Phase 0 3번/4번" 은 `references/phase0-design.md` 다 — **구현 계약을 쓰기 전에 그 파일의 3번(conventions 재대조)·4번(material decision 확인 세 가지)도 함께 읽는다.** 이 파일만 읽고 쓰면 컨벤션 대조 절차 없이 쓰는 것이다.

## 구현 시작 절차

1. 같은 피처 명령에 `--contract-draft`를 붙여 수용된 설계에서 초안과 .base를 받는다. 기존 초안을 임의로 덮지 않는다. `[CONTRACT PLAN]`의 활성 검사·정책·쓰기 권한, `[CONTRACT EVIDENCE]`의 적중 근거와 변경될 단언, worktree conventions를 대조한다. 제공된 초안을 사용할 때도 필수 검사를 그대로 거친다.
2. 직접 작성·수정할 때는 아래 구현 계약 작성의 해당 항목 1~4를 확인한다. stage IMPL에 설계를 유지하고 다음을 추가한다.
   - IMP마다 정확한 CREATE/MODIFY 경로, 이름이 계약인 심볼·소유 책임·외부 동작·상태 순서·필요한 설정과 테스트를 지정한다. 등록·내보내기·검사 경로와 영향받는 기존 테스트를 확인한다. 파일 삭제는 허용하지 않는다.
   - TST는 관찰 결과로 AUTOMATED AC를 덮는다. 기존 검사와 선택자로 충분하면 재사용한다. 빠진 단언은 기존 사례에 보강하고 새로운 실패 양상이나 명시적 요구에만 별도 사례를 추가한다.
   - DEC는 material 결정과 강제 규칙을 REQUIRED로 명시하고, 구현 표현은 DELEGATED로 남긴다. 실제 근거·변경 경로 연결·공용 책임 재사용·동작 분기를 확인한다. 불확실한 제품 결정은 사용자에게 묻는다.
   - unit 분할 전에 worktree에서 같은 규칙을 찾아 소유자를 정한다. 기능별로 나누고 읽기만 하는 경로는 쓰기 범위에서 뺀다. IMP와 TST는 각각 한 번만 소유한다. 필요한 의존을 연결하고 해당 동작을 검증할 최소 충분한 targeted_test argv를 고른다. 영향이 불명확하면 검사한다. 검사기·테스트 선택자가 있으면 실행 없는 계획을 확인한다.
3. 초안을 준비한 뒤 원래 러너 명령으로 검사를 받는다. 충돌·필수 경로·프로젝트 전제·검증 누락·새 권한 문제는 아래 해당 항목을 먼저 확인한다. 워커 진입 후 범위나 계약을 고치기 전에 러너의 변경 계획과 사용자 승인을 거친다.


## 구현 계약 작성 (`IMPL_DOCS_MISSING` 반환 시)

**완료 기준에서 역으로 배정한다.** 명시된 필수 목록이 있으면 기존 최종 검사 입력 전체를 읽고, 각 항목의 책임 unit·검사 근거·현재 판정 가능 여부를 맞춘다. 이미 충족, 맡았지만 미구현, 담당 없음, 근거 부족, 승인된 제외·대체를 구분한다. 일부를 보충했으면 남은 차집합과 중복을 함께 확인한다. 별칭을 필수로 따로 셀지, 실행 불가의 대상 환경과 원인, 보고서가 실제 쓰는 항목, 음성 테스트가 마지막 성공 사례에서도 살아 있는지는 소스를 확인한다. 기존 목록·검사가 없으면 새 보편 게이트를 만들지 않는다. 정리한 ID 배열과 담당 행이 이미 있으면 `bash <skill_dir>/scripts/compare-required-coverage.sh <ID 배열> <담당 행 배열>` 로 누락·중복·근거 없는 행을 한 번에 대조할 수 있다. 행은 `{id,unit,status,evidence}`, 상태는 `pass|planned|blocked|approved_exception`이고 승인된 제외에는 `decision`도 넣는다. 이 도구는 출처 근거와 실제 사용자 승인을 대신 판정하지 않으며 자동 실행되지 않는다.

**범위와 판단을 분리한다.** 이미 합의한 동작에 필요한 등록·렌더·검사 경로는 담당 unit의 scope와 대조한다. 잠긴 scope에 경로만 빠졌으면 설계를 다시 묻지 말고 그 경로·근거·영향만 승인 요청한다. 변경이 뒤 게이트에만 해당하면 그 책임 DEC에 붙인다. 공유 DEC는 실제 공통 동작이 달라질 때만 수정한다. 탐사용 코드가 필요하면 제품 경로가 아닌 기존 허용 임시 위치나 표준 입력을 쓴다. 직접 만든 것이라고 증명되지 않는 파일은 이름만으로 지우지 않는다.

`feature-run.sh --feature <id> --contract-draft` 로 현재 정본(설계 합의를 통과한 stage DESIGN)을 TOON 초안 `.agent-work/contract-draft.toon`(+ 기준 sha `contract-draft.base`)으로 받고, `stage: IMPL` 로 올린 뒤 아래 세 절을 채워 재실행한다. 형식은 `<skill_dir>/templates/feature-contract.toon` 이다. 피처의 첫 구현 계약은 `schema_version: 2` 다 — 받은 초안이 1 이면 2 로 바꾼다(`CONTRACT_VERSION_REQUIRED`. 이미 구현 계약이 있는 버전 1 피처는 `references/pipeline-contracts.md` 의 "계약 문서 버전"). 합의된 request·design 절을 재해석·번복하지 않는다(바꾸면 design 부터 재합의한다).
쓰기 전에 같은 `[SKILL REFERENCE]` 줄의 `[CONTRACT PLAN]` 경로(`contract-plan.json`)를 읽는다 — 이 worktree 에서 실제로 도는 검사의 명령·시점·정책 경로와 역할별 허용 연산이다. `rule_sources` 가 `unknown` 인 검사의 규칙은 명령 문자열로 추측하지 않고 검사 설정을 열어 확인한다(형식: `references/pipeline-contracts.md` 의 "계약 작성 계획").
같은 줄의 `[CONTRACT EVIDENCE]` 경로(`contract-evidence.json`)는 계약이 바꾸는 경로·이름을 적은 기존 테스트·검사·고정값 파일의 검색 결과다. 바꾸는 문구·상수·기본값·개수는 `.agent-work/contract-evidence.terms` 에 한 줄에 하나씩 적으면(선택) 함께 찾는다. 초안을 고친 뒤에는 `--contract-impact` 가 초안 기준으로 다시 찾는다. 참고 정보라 앞뒤 줄을 읽고 판단한다(형식: 같은 문서의 "계약 변경 영향 근거").
쓰기 직전에 Phase 0 3번(피처 worktree `conventions.md` 직접 Read·대조 — 경로는 러너 `[SKILL REFERENCE]` 줄의 `[CONVENTIONS]` 뒤)과 4번(material decision 마다 요구 출처 · 컨벤션 대조 · 실제 코드 경로 · 근거 경로)을 그 원문대로 거친다 — 이 반환에서 러너가 phase0-design.md 를 함께 가리키므로 여기에 다시 적지 않는다. 구현 계약에서 그 대조 대상은 `REQUIRED` DEC 로 정하는 구조·호출 흐름·이름과 근거(`evidence`)로 인용하는 기존 코드다. design 에 없는 제품 동작을 구현 계약에서 새로 추가하지 않는다.
수용 검사(관계·구조·소유·근거·placeholder, 설정했으면 프로젝트 preflight)에 걸리면 `CONTRACT_DRAFT_INVALID` 로 돌아온다 — 진단의 규칙 코드·pointer·ID·path·units 대로 고친다. 재실행 전에 `--contract-impact` 로 같은 검사 결과와 unit 영향을 모델 0회로 볼 수 있다. 자연어 값은 Concise English, 코드 인용·사용자 원문은 원문 그대로다.

검사는 형식(`SHAPE_SCHEMA`) 오류가 있으면 거기서 멈추므로 아래는 처음부터 맞춘다. 전체 정의는 `<skill_dir>/schemas/feature-contract.schema.json` 이다.
- 내용이 없어도 빈 배열로 적는 필수 필드: `request.amendments`, IMP 의 `symbols`·`evidence`, DEC 의 `evidence`, `control_flow` 를 쓴 DEC 의 `forbidden`, AMD 의 `supersedes`·`adds`·`affected_subjects`·`excluded_subjects`.
- DES `kind`: BEHAVIOR · API · DATA · ERROR · CONCURRENCY · SECURITY · INVARIANT. AC `mode`: AUTOMATED · MANUAL. `evidence.kind`: FACT · PRECEDENT. symbol `action`: ADD · MODIFY · REMOVE · USE. `reuse.choice`: REUSE · EXTEND · NEW.
- DEC `mode`: REQUIRED(이때 `change_refs` 필수) · DELEGATED. DEC `category`: EXTERNAL_BEHAVIOR · API_CONTRACT · PERSISTENCE · RESPONSIBILITY_PLACEMENT · REUSE · SECURITY · CONCURRENCY · TRANSACTION_LOCK · EXECUTION_MODEL · ERROR_SEMANTICS · IO_COST · ABSTRACTION · CONTROL_FLOW · USER_OR_CONVENTION · LOCAL_EXPRESSION.

설계 단계에서 연 근거는 다시 탐색하지 않는다: design 절을 쓸 때 열어 둔 `evidence`(path·줄 범위)는 그 뒤 그 경로가 바뀌지 않았으면(`git status`·`git diff -- <경로>` 로 확인한다 — 설계와 구현 계약 사이에는 워커가 돌지 않는다) 같은 사실을 다시 탐색하지 않고 그 범위만 다시 열어 대조한다. 바뀌었거나 범위가 불명확하면 다시 탐색한다. 이것은 오케스트레이터의 탐색 재사용일 뿐이다 — 검증자의 독립 대조를 대신하지 않고, 별도 증거 장부를 만들지 않는다.

1. **`implementation` 절 — 무엇을** 구현하는가(도메인 지식)를 **material implementation contract** 수준으로 확정한다. 계획서가 아니지만 코드 blueprint 도 아니다 — 워커가 제품·아키텍처·책임 경계·재사용 관계·비용 특성을 새로 선택하지 않을 만큼만 구체화한다.
   - `points`(IMP): 구현 대상마다 `design_refs`, `changes`(변경·생성 대상 경로와 파일 연산 — 아래 2번), 이름이 계약인 `symbols`(path·name·action, 필요한 경우에만 signature), `responsibility`(누가 판단·조립하는가), `behavior`(테스트할 observable behavior), 필요할 때만 `inputs`·`outputs`·`state`(외부 상태 변경)·`call_order`(중요한 호출·상태 변경 순서), 근거 `evidence`.
   - **이름을 바꾸면 어떤 계약이 깨지는가?** 외부 API, 기존에 재사용할 심볼, 다른 unit이 의존하는 인터페이스, 프레임워크 바인딩, 사용자나 규칙이 정확히 지정한 이름은 근거와 함께 고정한다. `public`·package 가시성만으로는 부족하다.
     같은 unit 안에서 새로 정의하고 모든 호출부를 함께 바꿀 수 있는 내부 메서드는 책임과 입출력 의미만 적는다. 동등한 시그니처와 이름은 워커가 정한다. 해당 항목은 `symbols`에서 빼고 남는 항목이 없으면 `symbols: []`로 둔다. DEC·호출 순서·테스트에도 그 이름을 다시 고정하지 않는다.
     예를 들어 기존 저장소에서 대상 ID만 배치당 한 번 읽는 결정에는 저장소·조건·반환 의미·호출 횟수를 적는다. 작명 패턴은 지키되 그 안의 이름이나 비용이 같은 쿼리 표현은 위임한다. 조회 책임이나 횟수까지 위임하지 않는다.
   - `tests`(TST): `acceptance_refs`·`implementation_refs`·`input_fixture`·`observable_assertion`(테스트 계약). INVARIANT 가 아닌 DES 는 AC(MANUAL 포함)가 가리키거나 그 DES 를 실현하는 IMP 를 TST 가 덮어야 한다(`TRACE_DES_UNVERIFIED`).
   - **기존 검증을 먼저 배정한다.** TST 는 확인할 동작을 기록한다. 새 테스트 함수·파일의 수를 정하지 않는다. 기존 테스트의 입력, 실제 진입점, 관찰 결과와 실행 선택자를 대조한다. 이미 회귀를 잡으면 해당 경로·사례를 `input_fixture` 에 인용하고 기존 검사를 실행한다. 바꿀 내용이 없는 테스트 파일은 `changes` 에 넣지 않는다.
     같은 경로에서 단언 하나가 빠졌으면 그 사례를 보완한다. 새 사례는 놓치는 실패 양상이나 사용자·프로젝트의 명시 요구가 있을 때 추가한다. 여러 AC 를 같은 입력과 단언으로 검증하면 `acceptance_refs` 로 묶는다. 구현 문자열·private helper 호출만 확인하면 실제 동작이 깨져도 통과할 수 있으므로 공개 진입점과 관찰 가능한 결과를 우선한다.
     각 AUTOMATED AC 는 TST 에 연결하고 TST 마다 소유 unit 을 하나만 지정한다. 별도 TST 를 맡지 않은 unit 은 `test_refs: []` 도 가능하다. 모든 unit 의 `targeted_test` 는 계속 필수다. 빈 명령이나 MANUAL 전환으로 검사를 생략하지 않는다.
   - 요구나 규칙에 전체 검증 대상이 명시돼 있으면 구현에서 새로 드러난 대상도 대조한다. 예를 들어 변경 쿼리마다 실행 계획을 요구하면 신규 조회도 해당 범위에 포함되는지 확인해 담당 unit과 검증 방법에 반영한다. 호출 횟수로 실행 계획 측정을 대신하지 않는다.
   - 쓰지 않는 것: private helper 이름·개수, local 변수 이름, local collection 배치, for/stream, 동일 overload 중 하나, 의미 차이 없는 intermediate result type, production pseudocode(material control-flow 가 복잡해 오해를 막을 때만 DEC 의 `control_flow` 로).
2. **변경 범위 — IMP 의 `changes`.** 이번 피처가 변경·생성하는 **정확한 경로**와 그 경로에 하는 파일 연산 `operation` 을 IMP 마다 적는다. 러너가 워커 진입 때 정본에서 실행 projection `feature-scope.json`(모든 changes 의 합집합)과 `implementation-units.json`(unit 별 scope)을 만들고 `feature-scope.lock.json`·`implementation-units.lock.json` 으로 확정한다 — 두 파일은 작성 대상이 아니다.
   - **읽기와 쓰기를 구분한다.** 분할 전에 같은 규칙을 쓰는 호출부를 unit 후보 전체에서 대조한다. 함수·상수·유틸을 새로 계획할 때는 이름과 도메인 용어, 값이 쓰이는 맥락으로 worktree 전체를 검색한다. 같은 의미와 변경 이유가 확인되면 기존 소유자를 재사용한다. 이름·값·구현 모양만 같거나 공통화가 의존 방향·비용·오류 처리를 바꾸면 합치지 않는다.
   - 공유 규칙을 처음 제공하는 IMP에 소유 위치와 실제 바뀌는 파일만 적는다. 소비 unit은 필요하면 공유 규칙의 DES·DEC를 `dependency_refs`로 연결한다. 읽거나 호출하기만 하는 파일은 `changes`에 넣지 않는다. 공용 파일·내보내기·호출부가 함께 바뀌면 해당 경로만 수정할 unit에 배정한다. 집계 책임과 검증한 값을 전달하는 타입도 프로젝트 규칙이 정한 위치에서 수정할 수 있는지 확인한다.
   - `CREATE`: 지금 없는 경로. `NEW_FILE_ROOT` 는 이것만 받는다(`CHANGE_OPERATION_KIND`).
   - `MODIFY`: 지금 있는 파일, 또는 같은 unit·앞 unit 의 `CREATE` 가 만드는 파일. 함수·분기를 없애는 것은 그 파일의 `MODIFY` 이고 symbol 의 `REMOVE` 로 적는다.
   - **바뀌는 동작을 단언하는 기존 테스트도 범위다.** `contract-evidence.json` 의 적중(특히 `in_changes: false`)에서 시작해 바꾸는 symbol·문구·상수·목록·개수를 확인하고, 결과가 달라질 테스트와 고정값 파일을 그 동작을 바꾸는 unit 의 `changes` 에 `MODIFY` 로 적는다. 등록·export·문서 목록처럼 개수를 세는 검사도 같다. 빠지면 워커는 범위 밖 테스트를 고칠 수 없어 `DOC_GAP` 으로 멈추고, 답·범위 확장·재개를 한 번씩 더 거친다.
   - `DELETE`: 항상 거부된다(`CHANGE_DELETE_DENIED`) — 아래 "파일 삭제가 필요할 때".
   "지금"은 워커 진입 기준선 tree(진입 전이면 현재 작업 트리)다. gitignore 된 파일은 없는 것으로 본다. 어긋나면 `CHANGE_OPERATION_MISMATCH` 다.
   이 계약의 `request.sources` 가 `path` 로 가리키는 파일은 `changes` 에 넣지 않는다(`CHANGE_REQUEST_SOURCE`). 출처 파일의 내용은 합의 지문에 들어가므로, 고치면 설계·구현 합의가 무효가 된다. 요구를 이 피처가 바꾸지 않는 별도 문서에 두고 그 문서를 출처로 쓰거나, 그 수정을 finalize 뒤로 미룬다. 워커 gap 의 범위 확장도 같은 이유로 그 경로를 거부한다.
   정확한 파일명을 미리 정할 수 없는 생성 경로(마이그레이션 등)만 `NEW_FILE_ROOT`(디렉터리 접두, `/` 로 끝남)로 최소한만 두며, **그 아래는 워커 진입 기준선(`worker-baseline.tree`)에 없던 경로의 생성·수정(A/M)만 허용**된다 — 이 피처가 만든 파일은 이후 라운드의 수정자·worker-fix 가 다시 고칠 수 있지만 삭제·유형 변경(D/T)은 위반이고, 기준선에 있던 파일의 수정·삭제도 `SCOPE_VIOLATION` 이다(소유 분류는 호출별 A/M 이 아니라 기준선 존재 여부).
   **파일 삭제가 필요할 때.** 경로가 범위 안이라는 것과 역할이 그 연산을 할 수 있다는 것은 다르다. 워커·수정자·디자이너는 어느 backend 에서도 파일을 지우지 못한다(역할 규칙과 훅). 요구에 실제 파일 삭제가 꼭 필요하면:
   1. 편집 역할의 권한 밖임을 사용자에게 알리고 누가, 언제(finalize 전·후), 어떻게 지우고 확인할지 묻는다.
   2. 답을 USER_DECISION 으로 기록하고, 확인 방법을 그 결정을 참조하는 `MANUAL` 수용 기준(AC)으로 적는다. AC 는 design 절이라 구현 계약 단계에서 더하면 설계부터 재합의한다 — 설계 때 알았으면 그때 정한다.
   3. 삭제는 `changes` 에 넣지 않는다. 사용자가 실제로 하기 전에는 "아직 수행하지 않음"으로 보고한다(`references/done-finalize.md`).
   하네스는 파일을 대신 지우지 않고, 빈 파일이나 표시 주석으로 바꾸라고 권하지도 않는다. 그런 대체를 사용자가 골랐으면 일반 `MODIFY` 이며 프로젝트의 주석 규칙이 그대로 적용된다.
   material decision 이 기대는 **설정·인접 파일**(타입 매핑·코드 생성 규칙이 있는 빌드 설정, 프레임워크 설정, 함께 바뀌어야 하는 테스트 지원 코드)도 그 결정 때문에 바뀌면 그 IMP 의 changes 에 넣는다 — 빠뜨리면 워커가 구현 중 범위 밖 파일 때문에 DOC_GAP 으로 멈춘다(Phase 0 4번 D).
   같은 규칙으로, 만들거나 바꾸는 요소를 저장소 구조·규칙상 **등록·내보내기·연결해야 하는 파일**(모듈 선언·index·레지스트리·라우트)과 그 요소에 저장소 규칙이 요구하는 **테스트 파일**도 같은 unit 이나 앞 unit 의 changes 에 넣는다(이미 있으면 MODIFY, 없으면 CREATE) — 검증자는 근거 자리를 인용할 수 있을 때 빠진 필수 경로를 막는다.
   **검사 대상이 달라지는 계약.** 생성 파일을 들여오거나 검사가 보는 범위를 바꾸면 계획의 활성 검사마다 실제 파일 선정·제외 규칙을 열어 그 파일이 어떻게 처리되는지 확인한다. 최종 lint 에서 제외돼도 빠른 검사·unit 검사에서는 제외되지 않을 수 있다.
   제외는 사용자가 승인한 파일에 대해서만, 그 파일을 고르는 모든 검사에 맞춰 계약에 넣는다. 생성 파일이라는 이유로 자동 제외하거나 검사를 끄지 않는다. 검사 대상인 것이 정상이면 그대로 둔다.
   기준선 tree 는 호출 전에 읽어 사후 판정에 넘기며 호출 중 파일이 바뀌면 `SCOPE_BASELINE_CHANGED` 로 중단한다. 경로는 canonical 이어야 한다(선행 `./`·`..` 금지). 워커·수정자가 projection 을 고쳐 범위를 넓히면 `SCOPE_MANIFEST_CHANGED` 로 중단한다. 범위를 바꾸려면 초안으로 changes 를 고쳐 수용한다(impl 재합의를 거친다).
   러너는 이 범위로 (1) 워커·수정자 호출 전후 write-set 을 대조해 범위 밖 변경이 있으면 원복 없이 `SCOPE_VIOLATION` 으로 중단하고, (2) 리뷰 diff 를 범위 경로로 한정하며, (3) 승인 지문을 범위 파일로 계산한다(다른 세션이 범위 밖 파일을 바꿔도 승인·verify 가 무효화되지 않음). 사용자 결정(DOC_GAP 해결)으로 파일이 더 필요하면 `UNDECIDED` 절의 범위 확장 요청으로 한다.
3. **`approach` 절 — 어떻게** 구현하는가. 단위는 함수가 아니라 **구현 결정**(DEC)이며, DEC 마다 `mode` `REQUIRED` 또는 `DELEGATED`, `implementation_refs`, `category`, `contract`, `basis_refs`, `evidence` 를 적는다.
   - **`change_refs` — REQUIRED DEC 가 요구하는 파일 변경.** REQUIRED DEC 마다 `{implementation_ref, path}` 목록을 적는다. 그 결정 때문에 바뀌어야 하는 파일만 넣고, 스스로 요구하는 변경이 없으면(불변식 등) 빈 목록이다.
     `implementation_ref` 는 그 DEC 의 `implementation_refs` 중 하나(`DECISION_CHANGE_REF_UNLINKED`), `path` 는 그 IMP 의 `changes` 가 덮는 경로(`DECISION_CHANGE_REF_OUT_OF_SCOPE`)여야 한다. 워커 gap 을 해결하는 DEC 는 그 gap 의 답이 `scope_extension` 으로 승인한 경로도 쓸 수 있다.
     다른 unit 의 IMP 를 참조하는 것은 읽기 의존일 뿐 그 파일의 쓰기 권한이 아니다. 그 파일을 바꿔야 하면 바꾸는 IMP 를 참조하거나 자기 IMP 의 `changes` 에 더한다(같은 파일을 여러 unit 이 차례로 고쳐도 된다).
   - **완성도 기준 = material contract 의 충분성.** 합의는 워커의 모든 판단을 제거하기 위한 것이 아니라, 워커가 소유하면 안 되는 제품·아키텍처·solution-shape 판단만 선점하기 위한 것이다. 판정 문장: 두 구현이 request/design/conventions 를 모두 만족하고 외부 동작·책임 배치·재사용 경로·상태 의미·안전성·의미 있는 비용 특성이 동일하다면, 서로 다른 production diff 가 나온다는 사실만으로 계약 공백이 아니다.
     **material decision**(사전 합의 대상) = 사용자에게 관찰되는 동작·API 계약 / 호출자가 의존하는 인터페이스·프레임워크 진입점 계약 / 영속 데이터 모델·정합성 / transaction boundary / concurrency·locking / 보안·권한·개인정보 경계 / layer·module·domain 의 responsibility placement / 기존 공용 책임의 REUSE·EXTEND vs 새 병렬 책임 / sync·async·background
     실행 의미 / retry·fallback·cache·error semantics / DB·network·외부 API 호출 topology·횟수 / 실제 요구 규모에서 의미 있게 다른 시간·공간 비용 / 되돌리기 어려운 새 production abstraction·type·state representation / 사용자·명시적 convention 이 직접 요구한 방식.
     **local implementation expression**(워커 소유) = 위 1번의 내부 메서드 표현 / local 변수 이름 / intermediate local vs inline / 같은 클래스 안의 private helper 추출 vs inline 과 그 signature / if vs switch / 단순 for vs stream / 동일 의미의 SDK·API overload / builder 표현 / 외부 상태·I/O·복잡도에 영향 없는 collection 생성 위치 / 작은 bounded in-memory
     collection 의 동등한 algorithm 표현 / 반환 직전 local 유무 / 포맷·import·line break / 같은 책임 안의 사소한 private control-flow(명시적 project convention 이 정한 것은 convention 우선). 역할 경계: 오케스트레이터가 material decision 을 결정하고, 워커는 그 안에서 저장소 관례에 맞는 가장 단순한 local 표현을 고르며, 리뷰어는 material 계약·convention·새 standalone
     abstraction 을 잡는다.
   - **REQUIRED — material decision 또는 사용자·convention 이 명시적으로 고정한 구현 계약만.** 예: "Extend the existing NotificationRepository; do not add a separate repository", "Call the external API once per batch", "Use a Redis lock", "Change state A then B inside one transaction", "Record FAILED without retry".
     항상 REQUIRED: 외부 관찰 동작·영속 데이터 정합성·보안/권한/개인정보 경계가 갈리는 선택, 사용자가 명시한 방식·기존 코드 재사용. 동등한 local expression 을 diff 동일성 목적으로 REQUIRED 로 선결정하지 않는다 — 그런 문장은 리뷰어가 material 계약으로 취급하지 않는다.
     근거는 `evidence`(path·줄 범위·fact) 또는 표준 기법 + `reason` 이다. 경로는 저장소 상대 경로다 — 수용 검사기가 워커 진입 기준선 tree(진입 전이면 현재 작업 트리에서 gitignore 된 파일을 뺀 것)에 있는 파일인지와 줄 범위를 확인하고(EVIDENCE 규칙), 맞지 않으면 `CONTRACT_DRAFT_INVALID` 로 돌려보낸다. gitignore 된 파일(`node_modules/`·`.agent-work/` 의 결과물 등)은 근거로 인용할 수 없다(`EVIDENCE_MISSING_FILE`) — 그런 사실은 `reason` 이나 문장에 적는다. design·implementation 절의 `evidence` 도 같다. `fact` 가 참인지는 검사하지 않는다(Phase 0 4번 D).
   - **DELEGATED — material contract 를 지키는 범위의 local implementation expression.** private helper 추출 여부, local 이름, local intermediate 유무, if/switch, for/stream, 동등 overload, 작은 local collection 표현.
     "아무렇게나" 가 아니다 — 워커는 명시적 project convention → 이미 선택된 material contract → 직접 범위의 명백한 기존 표현 → 언어·플랫폼 관용 표현 → 가장 단순한 직접 구현 순으로 정하며, 새 abstraction 을 만들어 자유도를 소비하는 것은 DELEGATED 의 기본 권한이 아니다.
     DELEGATED DEC 는 한 unit 의 IMP 만 직접 참조하고 `change_refs` 를 갖지 않는다(`DECISION_DELEGATED_MULTI_UNIT`·`DECISION_CHANGE_REF_MODE`). 여러 unit 에 걸리면 소유 unit 별로 나누고, "local 표현은 워커가 정한다"는 일반 규칙은 이미 모든 unit 에 적용되므로 따로 적지 않는다. 여러 unit 이 함께 지킬 불변식은 `REQUIRED` 로 둔다.
     DELEGATED 결정에는 기법을 적지 않으며, 워커는 결과 JSON 의 `delegated_choices` 에 material contract 에 가까워 리뷰어가 확인할 가치가 있는 선택만 보고한다. 리뷰어는 그 목록을 참고만 하고 코드 위치로 판정한다.
   - **단순성 의무.** 계약이 새 production structure(type·record·enum·context·result·helper layer·interface)를 직접 요구하려 할 때는 먼저 묻는다 — 이 구조가 요구사항·책임 경계·상태 모델 때문에 필요한가, 아니면 워커 선택을 제거하기 위해 만든 구조인가? 후자라면 만들지 않는다. `SendOutcome`/`Kind`/`ResultContext`/`private resultOf(...)` 같은 것을 branch 결과를 사전에 타입으로 고정하려고 발명하지 않는다 — 직접 값·기존 타입·local 변수로 충분하면 더 직접적인 쪽을 택한다.
   - **REQUIRED 의 선택 품질.** material 접근법을 REQUIRED 로 확정할 때는 요구와 기존 계약을 만족하는 후보 중 **가장 단순한 통상 해법**을 고른다. 우선순위: 사용자가 지목한 선례가 같은 문제를 푸는 방식(Phase 0 4번 A-2 — 먼저 확인하는 후보이지 복제 의무는 아니다) → 직접 범위의 명백한 precedent → 언어·플랫폼·표준 라이브러리의 표준 기능 → 직접적인 최소 구현. 새 추상화·새 의존성·별도 상태 구조는 앞선 방법보다 요구·기존 계약·필요한 비용 특성을 더 직접적이고 단순하게 만족한다는 구체적 이유가 있을 때만 고르고 그 이유를 `reason` 에 적는다.
   - **재사용 탐색(REUSE / EXTEND / NEW — DEC 의 `reuse`).** **새 responsibility boundary** 를 만드는 결정 — 같은 책임의 repository/service/helper 신설, 기존 공용 converter·query path 와 경쟁하는 새 경로, 공유 abstraction/interface, infrastructure component, 새 cross-domain/shared responsibility
     — 는 위 2번에서 찾은 같은 책임의 기존 구현을 대조하고 `choice` 를 `REUSE`(기존 symbol 호출) / `EXTEND`(기존 symbol 에 메서드·분기 추가) / `NEW` 중 하나로 명시한다. `NEW` 에는 `candidates_checked`(확인한 기존 symbol/path)·`closest_candidate`(가장 가까운 기존 후보)·`reason`(REUSE/EXTEND 가 요구를 만족하지 못하는 이유)이 있어야 하며, 없는 NEW 는 수용 검사기와 검증자가 막는다(검증자 `REUSE_DISCOVERY_GAP` — 어느 구현이 나은지는 정하지 않는다).
     요구에서 거의 자명하게 파생되는 feature-local 구조 — 새 DB table 에 대응하는 entity/row model, 새 API 계약에 대응하는 DTO/command, design 이 존재를 확정한 feature-local value carrier, 기존 책임과 경쟁하지 않는 단순 feature-local model
     — 와 같은 클래스 안의 단순 private helper 는 이 근거의 대상이 아니다. 워커는 REUSE/EXTEND 로 정해진 symbol 옆에 병렬 구현을 만들지 못하고(리뷰어 `CONTRACT_VIOLATION`), 명시적 NEW 가 없는 새 standalone 구조물은 `DOC_GAP` 으로 돌려보낸다.
   - **금지 문구(`control_flow.forbidden`).** 금지는 기본적으로 쓰지 않는다. 특정 대안이 요구 불변식이나 선택한 접근법을 깨뜨릴 때만 적고, 그때는 `invariant`(지켜야 할 불변식)와 `allowed_alternative`(허용 대안)를 함께 적는다. 수단 이름만 단독으로 금지하지 않는다(잘못된 형태: "No regex replace". 바람직한 형태: alternative "Replace each token in its own pass", invariant "Scan the input once left to right").
   - **탐색 범위와 근거.** 변경 파일·같은 모듈·직접 의존 코드·명시된 공용 위치·위 2번의 검색 결과에서 관련 코드만 연다. 여기서 기존 utility, 책임 배치, 재사용 경로, 상태 처리 invariant, 같은 유형의 호출부, 그리고 변경 대상 symbol 의 직접 호출부·피호출부(Phase 0 4번 C)를 확인해 implementation·approach 절에 반영한다. 저장소는 **오케스트레이터가 material contract 를 작성하기 위한 근거**다.
   - **reference code.** 따라야 할 precedent 는 그 DEC 의 `evidence` 로 **줄 범위**를 인용한다. 러너가 그 범위만 워커 프롬프트에 `[REFERENCE CODE]`로 직접 붙인다 — unit 호출은 그 unit closure 의 DEC evidence 만(unit 없는 호출·리뷰어는 모든 DEC), 겹치는 범위는 한 블록으로 합쳐지며, 참조당 100줄·블록 8개를 넘는 부분과 없는 파일은 표시되고(8개를 넘으면 그 unit 의 변경 경로와 이번 실패가 가리키는 파일의 블록이 먼저고, 그다음이 `contract-evidence.json` 에서 그 unit 의 경로·이름에 걸린 파일 중 지금도 그 경로·이름이 글자 그대로 있는 파일이다 — 근거를 만든 뒤 새로 언급한 파일은 이 차례에 들지 않는다) 원문 전체는 `.agent-work/reference-code/` 보관 파일에 있다.
     reference 가 고정하는 것은 책임 배치·재사용 symbol·material control-flow·상태 처리 invariant·project-specific API idiom 중 의미 있는 부분이다. incidental expression(local 이름·helper 개수·줄 구조·같은 의미의 overload·private extraction 여부)은 자동으로 contract 가 되지 않는다
     — 정확히 복제해야 하는 이유가 user decision·project convention·material contract 에 있으면 DEC 가 그 이유를 명시한다.
   - **제어 흐름(`control_flow`, 선택)** — 외부 동작이나 상태 변경 결과가 갈리는 함수에 "허용된 결정점을 열거하고 그 외 동작 분기를 금지"하는 계약을 쓴다. 모든 함수에 쓰지 않는다. 있는 DEC 는 REQUIRED 계약이고, 없는 함수라도 호출 순서·branch 조건·aggregation 위치는 위 REQUIRED 규칙대로 DEC 에 적혀 있어야 한다(워커는 계약에 없는 외부 동작·상태 결과를 새로 정하지 못하고, 리뷰어는 그런 추가를 `UNDECLARED_BEHAVIOR` issue 로 잡는다).
     계약 대상은 구문상의 조건문이 아니라 **동작을 달리하는 결정점**이다(루프 종료·관용적 빈값 확인·API 예외 변환·값 계산 boolean·exhaustive match 는 열거하지 않는다). 소스에 분기 ID 주석을 요구하지 않고, 리뷰어는 정상 대응하는 분기를 출력하지 않는다 — 계약 밖 결정점·중복 분기·누락된 분기만 issue 다.
     워커는 열거된 결정점만 구현하고 추가가 필요하면 UNDECIDED 로 돌려보낸다. `main_path` 는 호출 순서 사양이다 — `A → B → C` 로 정했으면 `A → C → B` 는 동작이 같아도 위반이다. 형식(템플릿 DEC-001): `branches`(id·`design_refs`·condition·outcome) / `main_path` / `forbidden`(alternative·invariant·allowed_alternative).
   - 제어 흐름은 request·design 절에 **이미 명시된** 동작을 옮기는 것이다. 모든 분기를 선제 예측하지 않는다 — 구현 중 실제 공백은 워커가 `DOC_GAP`으로 돌려보내고 사용자가 결정한 뒤 오케스트레이터가 approach DEC 에 동기화한다(`resolved_gap_refs`, 검증자 재합의 없음). 검증자는 명시된 요구 동작이 빠졌는지만 본다.
   - **완성도는 상세함의 양이 아니다.** 필요 없는 정보를 쓰지 않는다. 최적화 목표는 계약 길이의 최소화도 최대화도 아니라 **material contract 의 충분성**이며, 사소한 helper/local/collection 선택 때문에 DOC_GAP → 사용자 질문이 생기지 않는 것이다. 판정 예시는 `tests/solution-shape-cases.md`.
4. **`units` 절** — 위 두 절이 확정된 **뒤에** 그 구현 범위를 워커가 소화할 수 있는 **기능 단위(implementation unit)** 로 자른 실행 계획. impl 합의의 입력이라 impl PASS 지문에 포함되며, 바꾸면 impl 재합의를 거친다. unit 은 새 설계 판단이 아니다 — design·implementation·approach 절이 계속 source of truth 이고 unit 은 "이번 워커 호출이 그중 어느 계약을 구현하는가"만 정한다.
   unit 마다 `id`(순번 prefix + kebab, 유일, 배열 순서대로 증가)·`title`·`goal`·`implementation_refs`(그 unit 이 소유하는 IMP — IMP 하나는 unit 하나만 소유)·`test_refs`·필요하면 `dependency_refs`(소유하지 않지만 의존하는 DES·DEC 등)·`targeted_test` 를 적는다.
   - **targeted test 는 셸 문자열이 아니라 argv 다.** `{argv:[…], cwd:"WORKTREE_ROOT", env_policy:"PROJECT_ISOLATED", timeout_sec?}` — 셸 해석 없이 실행되고(공백·`;` 가 든 인자도 그대로), 하네스 내부 변수(`FEATURE_PROJECT_ROOT` 등)는 테스트 프로세스에 보이지 않으며 PATH 는 보인다. `argv[0]` 이 worktree 안 경로면 unit 진입 때 실행 가능한 파일이어야 하고(아니면 `UNIT_TEST_COMMAND_INVALID`), 자기 unit 의 changes 가 만드는 경로를 `argv[0]` 으로 쓰면 수용·게이트에서 거부된다.
   - **targeted test 로 무엇을 고르는가.** 이 unit 의 동작을 증명하고 다음 unit 이 그 위에서 진행할 수 있는 작업만 고른다. 앞 unit 의 목록을 그대로 복사하지 않는다. 앞 unit 의 테스트를 다시 고르는 때는 이 unit 이 그 테스트가 보는 코드·공용 fixture·설정·정책을 바꾸거나, 영향이 없다고 설명할 수 없을 때다(모르면 고른다. 이름이나 경로가 다르다는 것만으로 빼지 않는다). 뺀 테스트는 최종 `TEST_CMD` 가 돈다.
     선택자는 실행기가 받는 정확한 이름으로 적는다. 부분 이름·패턴은 뜻밖의 테스트를 고르거나, 틀린 것이 워커가 끝난 뒤에야 드러난다. 격리·시간 한도·환경이 같은 선택은 한 번의 호출에 합친다. 실행기에 실행 없이 계획만 내는 옵션이 있으면 초안을 쓰기 전에 그것으로 확인하고, `CONTRACT_PREFLIGHT_CMD` 가 선택을 검사하는 프로젝트면 수용 때 같은 검사를 받는다.
   - **분할 규칙.** unit 은 하나의 완결된 사용자/도메인 동작 또는 강하게 결합된 동작 묶음이다(접수+담당자 지정 / 환불 요청+상태 조회 / 환불 승인·반려·취소 …). Repository → Service → Controller 같은 레이어·파일·클래스 종류 기준 분할은 금지. 한 unit 이 끝나면 그 동작의 targeted test 가 가능해야 하고, 뒤 unit 은 앞 unit 이 만든 실제 코드를 쓸 수 있으며, 같은 파일을 여러 unit 이 순차 수정해도 된다.
     Jira subtask 와 1:1 로 강제하지 않는다. 한 워커가 여러 독립 기능을 동시에 구현해야 하면 너무 큰 것이고, 메서드·파일 하나 수준이면 너무 작다. **독립 화면·독립 기능이 여럿 한 unit 에 몰리면 응집도 기준으로 나눈다** — 서로 다른 화면(또는 서로 다른 진입점·사용자 동작)이 한 unit 에 들어 있고 각각 따로 targeted test 가 가능하면 그것은 unit 둘 이상이다(71파일·8화면이 한 unit 이었던 사례가 워커 턴 하나로 소화되지 않았다).
     파일 수의 고정 임계치나 추가 검증 Agent 는 두지 않으며, 반대로 한 동작을 여러 unit 으로 잘게 쪼개 CLI 호출 수만 늘리지도 않는다. 모든 unit 의 합집합은 implementation 절의 IMP 를 빠짐없이 덮고 unit 간 중복 소유가 없어야 한다(수용 검사기가 미소유·중복 소유 IMP 를 거부한다). 순서는 선행 동작이 먼저 오도록 정한다(배열 순서 = 실행 순서).
     3~8개가 흔한 크기지만 한도는 아니다. `depends_on`·`priority`·parallel 류는 존재하지 않는다(병렬화·DAG 를 만들지 않는다). 검증자는 ① IMP 를 빠짐없이 덮는가 ② 기능 단위인가 ③ 과대·과소 unit 이 없는가 ④ 순서가 선행 관계에 맞는가 ⑤ targeted_test 가 그 unit 을 검증하는가 ⑥ 계약에 없는 새 설계 결정이 없는가 만 보고, 더 좋은 분할을 제안하지 않는다.
   - **closure 가 계약 의존의 유일한 근거다.** 러너는 unit 레코드의 `implementation_refs`·`test_refs`·`dependency_refs` 와 소유 IMP 를 다루는 DEC 에서 출발해 레코드가 참조하는 모든 ID(다른 unit 이 소유한 IMP 포함 — 워커에게는 `dependencies` 로 읽기 전용으로 간다)·관련 AMD·참조된 USER_DECISION(`basis_refs` 포함)을 따라간 **closure** 를 unit 별 계약 스냅샷(`local.json`)으로 남기고, 어느 레코드도 참조하지 않는 사용자 결정·conventions·버전 묶음을 전역 입력(`global.json`)으로 둔다. closure 의 레코드가 바뀐 unit 만 stale 이 된다(TOON 표현·key 순서는 canonical 이 같아 영향 없음).
     특정 unit 에만 영향을 주는 impl 결정은 그 unit 이 가진 레코드의 `user_decision_refs` 로 참조한다 — 참조하지 않은 scope=impl 결정은 전역 입력이라, 바뀌면 완료된 모든 unit 에 영향 확정(`UNIT_CONTRACT_IMPACT_REQUIRED`)이 필요해진다.
   - **결정의 확산은 `--contract-impact` 로 본다.** "결정의 참조 확산" 절이 DEC 마다 직접 연결된 unit, 전이로 영향받는 unit 과 참조 경로, 연결된 다른 unit 의 IMP 를 보인다. 오류가 아니라 고칠 때 드는 비용의 안내이고, 개수로 막지 않는다. closure 를 손으로 계산하지 않는다.
   - **unit 별 내용은 그 unit 만 가진 레코드에 둔다.** unit 마다 다른 내용(특히 테스트 사례와 기존 기대값 변경 허용 목록)을 여러 unit 이 함께 참조하는 공용 DEC·DES 에 모으지 않는다 — 그런 레코드는 한 글자만 바뀌어도(워커 진입 뒤 gap 답 동기화 포함) 그 레코드를 closure 로 가진 unit 전부를 재실행 대상으로 만든다. 공용 레코드에는 모든 unit 이 지켜야 하고 바뀔 일이 드문 불변식만 둔다.


### 정책 정합성과 사전 기술 확인
질문을 만들기 전에 기존 REQ·DES·AC·IMP·필수 DEC·TST와 연결된 사용자 결정, 직접 영향 unit을 함께 대조한다. 하나의 정책은 일관된 한 선택으로 묶는다. 기존 외부 계약을 바꾸는 경우 충돌 문구와 영향받는 검사 전체를 밝혀 디자인/요구 변경 절차를 이용한다. 내부 방식만 정하는 것은 impl 결정이다. 제공자 설치 버전·옵션의 실제 기능, 대표 입출력 크기와 테스트 전제를 명세 확정 전에 가능한 범위에서 검증하고, 미검증 전제는 표시한다. 실제 로컬 앱 데이터·인증·서비스를 사용하는 실험은 하지 않는다. 환경 경로를 준수하는 비부작용 로컬 도구는 `scripts/feature-probe.sh -- <명령> ...`로 실행한다. 임시 HOME·XDG·cwd에서 실행하며 실제 계정 변수는 상속하지 않는다. 고정 절대 경로나 외부 부작용이 있는 프로그램에는 격리 보장이 없으므로 해당 프로브를 수행하지 않는다.
