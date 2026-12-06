# GOAL — Structured Feature Contract, Concise English & Input Optimization

## 0. 목표

feature-skill의 오케스트레이터가 자유 형식으로 `request.md`, `design.md`, `implementation.md`, `approach.md`를 작성하고, 디자이너·검증자·워커가 이를 다시 해석하는 구조를 제거한다.
깃허브 커밋 이력을 직접 url 검사하진 말고, 로컬 이력 커밋 중 일치하는 부분 있으면 참조 파일은 거기서 ㄱㄱ

- 오케스트레이터와 디자이너는 하나의 공통 템플릿과 스키마를 사용해 TOON(Token-Oriented Object Notation) 계약을 작성한다.
- 에이전트에 전달하는 계약은 TOON, 하네스가 저장·검사·비교하는 계약의 정본(SSOT)은 canonical JSON으로 통일한다. 변환은 LLM이 아니라 결정론적 codec이 수행한다.
- 피처별 Markdown 계약 파일을 신규 경로에서 완전히 제거한다. Markdown projection, heading/slug 해석, Markdown 동기화, Markdown fallback도 만들지 않는다.
- 구조·참조·권한·지문 오류는 유료 모델 호출 전에 차단한다. 의미적 정합성은 기존 독립 검증자가 판단한다. 오케스트레이터도 계약 작성 권한을 가진 검증 대상이지 스스로 승인할 수 있는 주체가 아니다.
- 기존 design/impl 합의 루프, 사용자 결정, DOC_GAP, unit 직렬 실행, 변경 영향 분석, 세션·체크포인트 재개, 리뷰·검증 게이트는 동작을 보존한다. 추가 에이전트나 합의 라운드를 도입하지 않는다.
- 오케스트레이터의 신규 내부 계약 서술과 모든 하위 역할의 모델 입력 지시문·스키마 설명을 Concise English로 통일한다. 사용자 원문과 사용자에게 전달하는 질문·답변은 원래 언어를 유지한다.
- 남아 있는 JSON 입력 전송 공백을 제거한다. 규범적 피처 계약은 TOON으로, 나머지 JSON 실행 문맥은 compact JSON으로 전달한다. 동일 정보를 이중 전달하지 않는다.

한 개의 피처로 진행하되 구조화 계약 전환, 영어화, 잔여 JSON 전송 최적화는 각각 독립적으로 검증한다. 구조화 계약 전환을 먼저 확정한 뒤 변경된 최종 프롬프트를 영어화하여 폐기할 Markdown 문서 규칙을 번역하는 이중 작업을 피한다. 관련 계약 버전은 최종 변경에 맞춰 일관되게 갱신한다. 토큰 실측·비용 A/B·유료 실모델 감도 회귀는 이번 범위에서 제외한다. 실제 절감률 또는 실모델 판정 동등성을 입증했다고 주장하지 않는다.

기준 소스는 `DEV-asdf-516/feature-skill` main `fc6d546058ee09beca2415b0f4ebd913e4893234`(2026-12-04)이며, 구현 시작 시 실제 최신 main과 대조한다. 이 지침은 구현 목표이며 해당 커밋 이후의 미확인 변경을 덮어쓰라는 지시가 아니다.

주요 검토 대상:
- [SKILL.md](https://github.com/DEV-asdf-516/feature-skill/blob/fc6d546058ee09beca2415b0f4ebd913e4893234/.claude/skills/feature/SKILL.md), [README.md](https://github.com/DEV-asdf-516/feature-skill/blob/fc6d546058ee09beca2415b0f4ebd913e4893234/README.md)
- `references/phase0-design.md`, `impl-docs.md`, `pipeline-contracts.md` 및 gap·escalation·reapprove·finalize 참조 문서
- `prompts/designer-revise-{design,impl}.md`, `validator-review-{design,impl}.md`, validator overlays 및 worker/reviewer/fixer 프롬프트
- `schemas/implementation-units.schema.json`, `spec-review.schema.json`(기준 커밋 v23), 기타 handoff/result schema
- `scripts/feature-run.sh`, `consensus-loop.sh`, `worker-invoke.sh`, `impl-review-loop.sh`, `contract-impact.sh`, `scripts/lib/contract/{consensus,unit,scope,review}.sh`, 관련 native bridge·session·검사·설치 코드와 회귀 fixture

TOON 참조: [공식 명세](https://github.com/toon-format/spec), [reference implementation](https://github.com/toon-format/toon). 확인한 공식 명세는 v4.4 Working Draft(2026-10-08)이다. 구현 시 지원되는 codec 및 호환 명세 버전을 확인하여 고정한다. 특정 언어·패키지에 대한 의존성 선택은 실제 배포 환경과 conformance 결과로 결정한다.

### 0.1 선행 구현 — 재구현 금지

다음은 기준 main에 이미 반영된 기능이다. 실제 HEAD에서 존재와 사용처를 재확인하고 동작을 유지한다. 이번 계약 전환에 필요한 입력 표현·참조 연결과 영어 지시문만 변경한다.

| 항목 | 현재 구현 근거 |
|---|---|
| 정상 native 요청 수용 뒤 동일 unit의 규칙 재주입 생략 | `scripts/worker-invoke.sh`: `role_session_accept`와 저널 결속 뒤 DONE인 native 수용 pass에서 `_WORKER_RULES_EPOCH`, `_WORKER_RULES_GEN` 복원 |
| Native 압축 관측 반영 | `worker_log_shows_compaction`: capture의 `compaction_observed` 확인, true/필드 누락/비정상 타입이면 전문 재전달 |
| 검사 계획 전달 최적화 | `check_plan_prepare` 및 `check_plan_prompt_block`: full/short와 계획 지문 변경 경계 |
| 구현 문맥 전달 최적화 | `worker-invoke.sh`, `scripts/lib/contract/unit.sh`: full/same/delta, fold 검증, 후보가 전문보다 작지 않으면 full, 세션·세대·압축 경계에서 재전달 |
| 참조 코드 중복 제거 | `scripts/lib/runtime.sh`, `worker-invoke.sh`, `impl-review-loop.sh`: unit별 인용 선택, 인접·중첩 범위 병합, key/sha 기반 생략, 원문 archive, 리뷰 라운드의 수용된 세션별 확인 집합 |
| Native Schema 압축 | `scripts/native-agent-bridge.sh`의 `native_role_payload`: `jq -c`로 스키마 compact 전송 |
| 전달량 관측 | `usage.jsonl`의 `delivery`, `prompt_bytes`, `tests/delivery-compare.sh` |
| 후속 단계 세션 교체 및 검사 계획 | `worker-session.sh`, `worker-handoff.schema.json`, 수정자 검사 계획, 후속 단계 경계 교체 |

기존 epoch·context snapshot·reference known 집합을 위한 별도 캐시나 원장을 만들지 않는다. 현재 세션·압축·재실행 안전 경계를 약화하지 않는다. 이미 compact인 스키마와 delta JSON을 다시 압축하거나 별도의 압축 계층을 만들지 않는다.

## 1. 최종 데이터 모델 및 파일 경계

### 1.1 파일의 책임

| 산출물 | 형식 / 책임 |
|---|---|
| `request.txt` | 최초 사용자 요구 원문, 변경 불가. 사용자 제공 스펙·이미지는 기존 실제 자료 참조 또는 보존된 스냅샷으로 연결 |
| `feature-contract.json` | 피처의 구조화 계약 정본. request/design/implementation/approach/units |
| `decisions.jsonl` | 실제 사용자 결정과 디자이너·수정자의 disposition을 구분한 append-only 원장 |
| TOON 입력/수정 후보 | 오케스트레이터·디자이너의 작성 인터페이스 및 역할 전달용 임시 payload. 승인 정본 아님 |
| `feature-scope.json`, `implementation-units.json` | 기존 실행기에 필요한 경우에만 정본에서 결정론적으로 만든 실행 projection. 별도 작성·승인 정본 아님 |
| 상태/lock/리뷰 결과/usage 등 | 기존 JSON·JSONL·텍스트 로그의 목적과 불변식을 유지 |

모든 피처 파일은 기존과 같이 전용 feature worktree의 `.agent-work/`에 둔다. 원본 작업 트리를 변경하지 않는다. 사용자 원문은 유효한 source ID로 연결하며 TOON이나 JSON 변환 과정에서 원문을 요약·수정하지 않는다. 원문이 모델에 전달되어야 하는 경우 필요한 실제 내용도 함께 전달한다.

TOON은 계약의 전송·작성 표현이다. `.toon` 원본과 JSON을 두 개의 수정 가능한 정본으로 관리하지 않는다. 생성된 scope/unit projection도 직접 수정할 수 없으며 정본과의 불일치를 감지하면 안전한 재생성 또는 명시적 중단을 수행한다. 실행 중인 lock을 재생성으로 덮지 않는다. 승인 및 지문은 JSON 정본과 해당 의존 입력에 기반한다.

기존 `SKILL.md`, `README.md`, `references/*.md`, 역할 프롬프트, 프로젝트 `conventions.md`, 사용자가 제공한 Markdown 스펙 등 행동 지침·외부 입력은 유지한다. 제거 대상은 **하네스가 작성·관리하던 피처 계약용 Markdown**뿐이다. 사람이 계약을 보고 싶을 때는 현재 JSON/TOON을 조회한다. 별도 Markdown 출력 파일을 의무적으로 만들지 않는다.

### 1.2 단일 공통 스키마와 템플릿

설치 산출물에 `schemas/feature-contract.schema.json` 및 `templates/feature-contract.toon`을 배포한다(경로명은 기존 구조와 일관되게 확정). 스키마는 JSON Schema로 정의하며 공통 레코드 정의와 단계 조건을 포함한다. 템플릿은 스키마와 동일한 구조의 유효한 작성 예시여야 한다. 템플릿과 schema drift를 테스트한다.

DESIGN 단계는 request/design까지만 요구한다. design PASS 또는 기존 USER_RESOLVED 후 IMPL 단계의 레코드를 추가한다. `stage`는 작성된 계약의 최고 단계이고 실제 실행 상태·승인 여부가 아니다. 이미 IMPL까지 작성한 피처의 design 재합의 시 downstream 데이터를 자동 삭제하지 않는다. 상위 계약 변경으로 기존 downstream 참조가 stale인 경우 그 내용을 보존하되 유효한 상위 재합의를 막거나 stale 계약으로 worker를 시작하지 않는다. 해당 단계의 유효성 검증과 이후 downstream 재작성·재합의 경계를 구분한다.

| 레코드 | 주요 필드 / 역할 |
|---|---|
| root | `schema_version`, `feature_id`, `stage`, `request`, `design`, IMPL에서 `implementation`, `approach`, `units` |
| `request.sources[]` (`SRC-*`) | `kind`, `path` 또는 `verbatim`(실제 원문/스펙 출처). request.txt 원문과의 연결은 검증 가능해야 함 |
| `request.requirements[]` (`REQ-*`) | `kind`(동작·제약·비범위 등), `statement`, `source_refs`, 필요 시 `user_decision_refs` |
| `request.amendments[]` | `id`, `date`, `user_decision_ref`, `supersedes`, `adds`, `affected_subjects`, `excluded_subjects` |
| `design.contracts[]` (`DES-*`) | `kind`, `requirement_refs`, `statement`, `basis_refs`, `evidence`, 필요 시 사용자 결정 참조 |
| `design.acceptance[]` (`AC-*`) | `design_refs`, `mode`, `scenario`, `observable` |
| `implementation.points[]` (`IMP-*`) | `design_refs`, `changes`, `symbols`, `responsibility`, `behavior`, `evidence`, 필요한 input/output/state/call order 계약 |
| `implementation.tests[]` (`TST-*`) | `acceptance_refs`, `implementation_refs`, `input_fixture`, `observable_assertion`, 필요 시 `setup_boundary` |
| `approach.decisions[]` (`DEC-*`) | `implementation_refs`, `mode`(REQUIRED/DELEGATED), `category`, `basis_refs`, `evidence`, 필요한 contract/reason/reuse/control_flow/resolved_gap_refs |
| `units[]` (순번-kebab ID) | `title`, `goal`, `implementation_refs`, `test_refs`, 필요한 공통/설계 의존성, `targeted_test` |
| journal records | 사용자 결정: `id`, `scope`, `question`, `answer`, 필요 시 `link.kind/key`, 실제 사용자 출처. 디자이너/수정자 판정: 역할·단계·round·issue ID·disposition·reason |

`changes`는 `kind`(EXACT_FILE/NEW_FILE_ROOT), `path`, `purpose`를 가진다. `symbols`는 `path`, `name`, `action`, 필요 시 material signature를 가진다. `evidence`는 종류·실제 경로·시작/끝 줄·근거/선례 구분·확인된 사실, 필요 시 symbol을 가진다. 새 shared responsibility에 대한 NEW는 재사용 탐색 근거를 조건부로 요구한다. 상세 계약이 필요 없는 경우 빈 배열 또는 스키마상 optional 필드 생략을 허용한다. 무관한 필드에 가짜 값이나 의미 없는 N/A 문장을 채우게 하지 않는다.

### 1.3 작성 형식 예시 (TOON)

아래는 가상의 주문 조회 피처에 대한 DESIGN 단계 예시다. 실제 저장소 경로나 코드 근거가 아니다. 구현에서는 선택한 codec의 버전으로 유효한 전체 DESIGN/IMPL 템플릿을 생성하고 검증한다.

```toon
schema_version: 1
feature_id: order-summary
stage: DESIGN
request:
  sources[1]{id,kind,path}:
    SRC-001,USER_REQUEST,.agent-work/request.txt
  requirements[2]:
    - id: REQ-001
      kind: BEHAVIOR
      statement: Return the loaded order status.
      source_refs[1]: SRC-001
    - id: REQ-002
      kind: CONSTRAINT
      statement: Do not introduce another database query.
      source_refs[1]: SRC-001
  amendments[0]:
design:
  contracts[2]:
    - id: DES-001
      kind: API
      requirement_refs[1]: REQ-001
      statement: Expose the loaded order status in the summary response.
      basis_refs[1]: REQ-001
      evidence[0]:
    - id: DES-002
      kind: INVARIANT
      requirement_refs[1]: REQ-002
      statement: Preserve the existing query count.
      basis_refs[1]: REQ-002
      evidence[0]:
  acceptance[2]:
    - id: AC-001
      design_refs[1]: DES-001
      mode: AUTOMATED
      scenario: Request a summary for a PAID order.
      observable: The returned status equals PAID.
    - id: AC-002
      design_refs[1]: DES-002
      mode: AUTOMATED
      scenario: Request an existing order summary.
      observable: Query count does not exceed the established baseline.
```

같은 스키마의 IMPL 계약에서는 `IMP-001`이 두 DES를 실현하고, `DEC-001`이 기존 조회 결과 재사용을 REQUIRED로 결정하며, `TST-001`이 두 AC를 검증한다. `01-order-summary` unit은 해당 IMP/TST를 소유하고 기존 material 참조를 명시한다. 실행 사양의 예시는 다음과 같다.

```toon
targeted_test:
  argv[4]: ./gradlew,test,--tests,*OrderServiceTest
  cwd: WORKTREE_ROOT
  env_policy: PROJECT_ISOLATED
```

위 예시는 필드 구조를 설명한다. 전체 구현 계약에 실제로 필요한 evidence, scope, symbol, 사용자 결정은 worktree에서 확인하여 작성한다. 템플릿의 예시 데이터가 실제 피처 계약으로 유입되면 안 된다.

## 2. TOON codec과 저장 트랜잭션

단일 공용 codec/API를 통해 `decode(TOON) → validate(JSON) → canonicalize(JSON)` 및 `encode(JSON) → TOON`을 제공한다. 모델이 변환하지 않는다. 공식 명세와 호환되는 codec을 사용하고 독자적인 TOON 유사 문법, LLM 기반 파서, 자체 YAML 변형 등을 만들지 않는다.

- TOON 파서·encoder 버전과 옵션(들여쓰기, delimiter, strict 정책 등)을 고정한다. 설치에서 의존성과 라이선스를 검증하고 기존 실행 환경 및 macOS/Linux 호환성을 확인한다. 실행마다 네트워크로 최신 패키지를 설치하지 않는다.
- malformed 입력, 중복 key, 잘못된 배열 길이·열 수·indent, 알 수 없는 필드, trailing 데이터, 유효하지 않은 인코딩·타입을 거부한다. 선택한 codec이 중복 key 등 필요한 거부 조건을 지원하지 않으면 검증 경계를 보강하거나 다른 codec을 선택한다. 느슨한 파싱·자동 수정·부분 수용은 금지한다.
- 빈 문자열/빈 배열/빈 객체/누락/null, 문자열과 숫자/boolean의 구별, 한국어·Unicode·줄바꿈·따옴표·delimiter 포함 값, 안전한 수치 범위, 배열 순서 등 JSON 의미를 정확히 보존한다. encode/decode round-trip 동일성을 검사한다. 모든 배열을 억지로 표 형태로 평탄화하지 않는다.
- canonicalization은 키 순서·공백 같은 표현 차이만 제거한다. 배열 순서와 실제 문자열·ID·근거는 보존한다. 해시 입력의 버전과 규칙을 명시한다. 원문과 근거 텍스트를 tokenizer 최적화 명목으로 자의적으로 요약하지 않는다.
- 역할별 TOON 수정 후보는 해당 입력 revision/fingerprint에 묶는다. 현재 정본과의 일치, 스키마, 교차 참조, 역할 권한, append-only 원장 및 기존 lock 규칙을 확인한 다음 원자적으로 반영한다. 실패 시 기존 정본·승인·상태를 보존한다. 다중 파일 저장 시 부분 반영과 중단 후 복구를 명시적으로 처리한다.
- 에이전트는 정본 JSON 또는 생성 manifest/lock을 직접 고쳐 검사를 우회할 수 없다. native와 app_server 등 모든 지원 backend에서 동일한 수용 경계를 적용한다. 검사 실패는 오류 코드, JSON pointer/계약 ID, 최소 진단으로 작성자에게 돌려준다.

기존 `spec-review`, `impl-review`, `worker-result`, `worker-handoff` 등 도구가 JSON schema를 강제하는 결과 프로토콜은 JSON으로 유지한다. Native JSON Schema의 compact 전송과 Codex App Server의 구조화된 `outputSchema` 역시 유지한다. 이번 전환의 대상은 **피처 계약 작성·전달**이지 모든 모델 출력 및 실행 상태의 무조건적인 TOON 변환이 아니다. JSON 결과는 기존 구조 검사를 계속 받는다.

## 3. material contract 작성 규칙

기존 Phase 0 / impl-docs의 실제 의미 규칙을 보존한다. 동일 문구를 각 역할 프롬프트에 불필요하게 복제하지 않고 공통 계약 정의를 참조하도록 한다. 역할별 필수 규칙 및 fresh 세션에서 필요한 실제 지시의 전달은 생략하지 않는다. 기존 프롬프트 조립기를 사용하며 별도 범용 프롬프트 엔진을 도입하지 않는다.

- 사용자 원문과 스펙을 보존한다. 요구 변경은 실제 사용자 결정 ID 및 새 요구/amendment를 append하고 대체 범위·예외·제외를 명시한다. 모델의 주장만으로 사용자 승인이나 신규 요구를 만들 수 없다. 변경하지 않은 기존 요구는 유지한다.
- 문서 작성·수정 직전에 해당 worktree의 `conventions.md`를 기존 규칙대로 직접 읽고 material decision 및 인용하는 선례를 대조한다. 파일이 없으면 기존 선택 파일 규칙을 따른다. convention이 기존 코드와 충돌하면 convention 우선이다.
- material decision마다 요구 출처, 적용 convention, 실제 직접 호출부·피호출부, 반환값과 소비자, 기존 책임·재사용 경로 및 사실 근거를 확인한다. 사용자가 지목한 선례의 관련 경로는 끝까지 확인한다. 전역 코드 감사나 불필요한 증거 표는 만들지 않는다.
- `REQUIRED`는 기존 material decision(외부 동작·API/public 계약·영속 데이터·책임 배치·재사용·보안·동시성·transaction/lock·sync/async·retry/fallback/cache/error·의미 있는 I/O 및 비용·명시 사용자/convention 요구)에만 사용한다. `DELEGATED`는 동등한 local expression으로 워커에게 위임한다. private helper, local naming, for/stream, 동등 overload, bounded collection 선택을 이유 없이 고정하지 않는다.
- 새 shared responsibility의 REUSE/EXTEND/NEW 선택은 기존 규칙대로 기록한다. NEW에는 확인한 기존 후보·가장 가까운 후보·재사용/확장 불가 근거가 있어야 한다. 기존 feature-local model 및 같은 클래스 private helper 예외를 유지한다.
- 제어 흐름 계약은 외부 동작 또는 상태 결과가 달라지는 material 분기에만 작성한다. 필드 수를 채우기 위해 새로운 방어 분기·잠금·타입·fallback·추상화를 만들지 않는다. 금지 대안에는 보호해야 하는 invariant나 허용 대안을 명시한다.
- 테스트는 observable behavior, fixture 의미, 필요한 setup 경계만 고정한다. 테스트 내부 표현·TDD·커버리지 수치·새 동작은 추가 의무가 아니다.

## 4. 결정론적 계약 게이트 및 추적성

모든 역할이 같은 schema와 검사기를 공유한다. JSON Schema는 구조·타입·enum·조건부 필드를 검증하고 별도 공용 검사기는 관계·권한·실행 조건을 검증한다. 동일 규칙을 각 프롬프트의 자연어 판단에 맡기지 않는다.

| 검사 | 내용 |
|---|---|
| SHAPE | 버전, 필수 필드, 타입, enum, unknown field, 금지 placeholder, 단계별 필드 |
| ID | 안정적 ID의 유일성, 참조 종류, dangling reference, journal 연결, 삭제/변경된 ID의 영향 |
| TRACE | SRC→REQ→DES→IMP→unit, IMP→DEC, DES→AC→TST→unit의 연결 및 coverage. 자동 검증 AC는 TST에 연결. 제약·비범위·수동 검증·공용 불변식의 정상적 표현 허용 |
| SCOPE | worktree 내 canonical 경로, 기존 exact/root 권한·baseline 의미, scope와 unit 소유·참조의 일치 |
| EVIDENCE | 기존 사실 근거의 실제 파일 및 줄 범위, 물리 경로 이탈, symbol 참조 형식. 생성 예정 파일과 기존 사실 증거를 구분 |
| DECISION | material category/mode 조건, NEW의 조건부 근거, user decision scope, amendment/gap/escalation 연결, append-only 및 작성 권한 |
| TEST | argv·cwd·환경 정책·선택 timeout·필요 실행 조건 및 fixture 격리 정책. 검사 중 임의 테스트 실행 금지 |
| OWNERSHIP | 역할·단계별 허용 레코드 diff, 승인 upstream 보존, 사용자 결정 원장·lock·checkpoint 보호 |

`feature-run.sh`의 단계 진입 및 재개, validator/worker 등 역할 호출 전, designer 수정 후, 승인된 계약 소비 직전에 적용한다. 구조 오류는 기존 exit/status 계약에 맞게 fail-closed 처리한다. 신규 오류 detail은 machine-readable rule code를 사용한다. 오케스트레이터 입력 오류 때문에 validator/designer/worker/fixer를 호출하거나 worker retry를 차감하지 않는다. designer 수정 자체가 불수용된 경우에도 worker에게 넘기거나 PASS를 만들지 않는다.

스키마 통과는 사실의 정확성이나 설계의 충분성을 증명하지 않는다. 원래 사용자 요구에서 빠진 REQ, 허위 근거의 의미, 잘못된 책임 배치, 실제 convention 충돌 및 material 선택의 미결정 여부는 기존 검증자의 독립 대조 대상이다. 형식 오류를 고쳤다고 의미 오류가 해결됐다고 판단하지 않는다.

## 5. 기존 역할·합의 프로토콜 유지

| 역할 | 읽는 계약 | 수정 권한 |
|---|---|---|
| 오케스트레이터 | 공통 템플릿/schema, 실제 요구·코드·conventions 및 현재 계약 | 현재 단계 초안, 실제 사용자 결정, 기존 승인 절차로 허용된 변경 |
| design 디자이너 | request/design, design scope 사용자 결정, blocker와 근거 | design 레코드와 해당 disposition만 |
| impl 디자이너 | 합의 design 및 implementation/approach/units, 해당 사용자 결정, blocker와 근거 | implementation/approach/units 및 disposition만. design/request와 feature 전체 scope 변경 불가(정본에서 파생한 전체 scope의 수정 전후 비교로 간접 범위 확대·축소도 차단) |
| 검증자 | 단계별 구조 검사를 통과한 계약, 실제 원문·직접 코드·conventions 및 해당 scope 사용자 결정 | 기존 검증 결과 JSON만, read-only |
| 워커·리뷰어·수정자 | 승인 계약의 해당 unit/리뷰 범위와 실제 근거, 기존 역할 규칙 | 기존 역할별 source/result/disposition 권한. 계약 자체 수정 불가 |

`design → validator ↔ designer → design 합의 → impl 초안 → validator ↔ designer → impl 합의 → unit worker/targeted test → review/fix → verify` 순서 및 상태 의미를 유지한다.

검증자는 현재와 같이 호출마다 fresh 세션이다. 최초 검증은 해당 단계 전체의 최소 blocking 사유만 본다. Round 2+는 기존 blocker 종결 및 수정이 만든 직접 회귀만 본다. 이전 blocker의 구조화된 증거와 실제 레코드 diff를 전달하고 디자이너의 판단 과정·ACCEPT/REJECT 사유는 전달하지 않는다. `VALIDATOR_PROFILE`은 판단 전략만 바꾸고 계약·권한을 바꾸지 못한다.

현재 `spec-review.schema.json`의 verdict/action/category/evidence_type/origin 및 blocker 입장 조건은 보존한다. 참조 형식과 계약 버전만 필요한 범위에서 변경하며 새로운 의미적 blocker 범주를 발명하지 않는다. `basis_refs`, `conflict_refs`, `code_refs`, `revision_ref` 등을 기존 문서 line/heading 대신 타입이 구분되는 계약 ID·필드 경로와 실제 소스 경로/줄 범위로 전환한다. 검증자 결과·디자이너 disposition·worker/reviewer gap은 정확한 ID로 연결한다. 수정 전후 diff와 revision origin 역시 ID/필드 경로로 검증한다. 계약 ID만 적었다고 실제 의미상 위반 증거가 있는 것으로 간주하지 않는다.

검증자와 디자이너는 동일 schema와 템플릿, material 규칙을 공유한다. 오케스트레이터 전용의 별도 문서 규칙이나 역할별 임의 형식은 만들지 않는다. validator에게 제품 설계·개선 제안 권한을 추가하지 않고, designer에게 검증자가 제안한 구현을 무조건 복사할 의무도 주지 않는다.

## 6. Unit 실행, 지문 및 재개

### 6.1 Unit·범위·검증

- 기존과 같이 unit은 완결된 사용자/도메인 동작 또는 강하게 결합된 동작 묶음이다. 배열 순서 = 실행 순서. 레이어 분할, DAG, worker pool, 병렬 실행은 도입하지 않는다.
- `implementation.points[].changes`와 unit의 implementation ID를 기반으로 기존 feature/unit scope를 결정론적으로 도출한다. exact path 및 new file root의 기존 권한과 worker baseline 분류를 유지한다. 같은 파일의 순차 unit 수정은 허용한다. implementation point의 누락·중복 소유는 차단한다. path 중복 자체를 unit 중복 구현으로 오판하지 않는다.
- 기존 manifest를 투영하는 경우 ID 기반 참조로 전환하고 heading/slug fallback은 제거한다. `requirements` 등 파생 필드는 실제 연결에서 계산한다. unit이 의존하는 설계·공용 불변식·approach·test는 ID를 통해 결정한다. 의존성이 불명확하면 기존 영향 확정 절차로 중단하며 자동으로 무관하다고 추정하지 않는다.
- targeted test는 argv 배열, cwd=WORKTREE_ROOT, env_policy, 필요한 timeout으로 표현하고 shell 문자열을 추측/재해석하지 않는다. 복합 명령은 프로젝트 스크립트 또는 명시적 인터프리터 argv로 표현한다. 검사와 실행의 차이를 유지하며 실제 테스트 통과를 schema 검사로 대체하지 않는다.
- `FEATURE_PROJECT_ROOT` 등 하네스 내부 실행 환경 누수를 막고, 프로젝트에 필요한 PATH·명시 허용 환경은 보존한다. nested smoke는 자체 fixture/worktree를 사용한다. 실행 환경/manifest 결함이 독립적인 증거로 확인되면 worker-fix/retry를 발행하지 않는다. 원인 불명은 자동 PASS 또는 무조건 하네스 결함으로 판정하지 않는다.

### 6.2 지문과 변경 영향

- design PASS: request 원문·출처·요구/변경·design, design scope 사용자 결정, 기존 conventions 계약 및 schema/checker version.
- impl PASS: 상위 계약 + implementation/approach/units/derived scope + design/impl 사용자 결정 + conventions 및 관련 버전.
- editable/upstream/pass 지문 분리 유지. `stage` 증가·downstream-only 수정·일반 disposition 추가·TOON 표현 차이로 상위 PASS를 무효화하지 않는다. 실제 계약의 변경과 schema version 변경은 누락 없이 감지한다.
- unit fingerprint: 해당 unit 객체, 참조하는 계약 ID와 전체 의존 레코드 내용, 관련 user decision/gap, 공용 불변식 및 기존 전역 입력으로 구성한다. ID를 통해 도달 가능한 의존성을 반영하되 무관한 downstream 계약까지 전역 지문에 넣어 재실행을 늘리지 않는다. 공용 레코드 변경은 모든 실제 의존 unit에 전파한다. 필요한 사용자 affected/unaffected 확정, 기존 완료 prefix의 순차 재개, session rotation/resume 및 변경 계약 전달을 보존한다.
- 리뷰 승인 지문, post-run report/reapproval provenance, native pending 요청 stale/권한 검사, 기존 worktree/index/scope/lock 보호, 사용량 원장 및 종료코드 의미를 유지한다. 기존 승인을 구조 변경 과정에서 조용히 승계하거나 지문 비교를 건너뛰지 않는다.

### 6.3 사용자 결정과 DOC_GAP

`decisions.jsonl`에서 `USER_DECISION`, designer/fixer disposition을 별도 타입으로 검증한다. `scope=design|impl`은 질문 발생 단계가 아니라 최초 영향 단계다. `link.kind/key`로 기존 escalation ID, worker-gap, review-issue 및 반복 ID 구분을 정확히 보존한다. 원문 답과 과거 기록은 append-only이며 scope가 불명확하면 추정하지 않는다.

기존 `ASK_USER`/`DEADLOCK`/`MAX_ROUNDS` 이후 모든 blocker에 실제 사용자 답이 있고 정확한 연결·상위 입력 불변 조건·필요한 문서 반영이 충족될 경우에만 `USER_RESOLVED` 0회 재호출 경로를 유지한다. 이는 validator PASS가 아니다. 이후 downstream gate는 정상적으로 진행한다.

DOC_GAP은 사용자가 결정한 범위의 approach 레코드만 최소 수정하고 해당 gap key와 연결한다. 종전의 gap 좁은 동기화 및 영향 없는 unit 보존, validator/designer 재호출 0회 조건을 유지한다. 신규 제품 요구, scope 변경, 무관 계약/다른 unit 변경은 원래 재합의·영향 확인 경로로 돌아간다. 계약 잠금·승인 파일 수동 삭제를 새로운 해결 방법으로 만들지 않는다.

## 7. 역할 프롬프트 영어화 및 입력 최적화

이 절은 구조화 계약 전환 후 적용한다. 새 계약의 필드와 역할별 권한을 기준으로 프롬프트를 정리하며, 별도 번역 피처나 두 번째 계약 버전 전환을 만들지 않는다. 표현 간소화는 의미 변화의 근거가 아니다.

### 7.1 영어화 대상

기본 경로: `.claude/skills/feature/`.

- `prompts/` 전체(하위 디렉터리 포함). Validator의 design/impl 템플릿과 `validator-overlays/*.md`, Designer의 design/impl 수정 템플릿, 모든 Worker 템플릿, `reviewer.md`, `fixer.md`. 최신 HEAD의 실제 목록과 호출 지점을 조사해 누락 없이 반영한다.
- 모델에 직접 전달되는 동적 지시문: `consensus-loop.sh`, `impl-review-loop.sh`의 `PREV_CONTEXT`, `worker-invoke.sh`의 규칙·문맥·변경 계약·미결정 안내, `check-plan.sh`의 모델용 안내, `lib/runtime.sh`의 참조 코드 안내·오버레이, `native-agent-bridge.sh`의 생성 agent 정의·인계 wrapper·output contract, backend/훅 및 다른 모델 입력 생성 경로. 최신 full/same/delta, reference 생략·archive 안내, 수정자 검사 계획, 후속 단계 fresh worker 문맥 안내도 포함한다.
- 모델 입력 또는 모델 생성 계약에 사용되는 JSON Schema의 자연어 설명(`description` 등). 영어화 자체를 이유로 필드명·타입·required·enum·정규식·제약·기계 계약을 변경하지 않는다. 구조화 계약·ID 참조·버전 전환에 필수적인 변경만 앞 절의 정의에 따른다. 런타임 내부 전용 스키마는 모델 입력이 아닌 경우 일괄 번역하지 않는다.
- 오케스트레이터가 신규 TOON 계약의 자연어 값(요구의 해석, 설계, 구현 결정, 사실·판정 근거)을 작성할 때 간결한 영어를 기본으로 하도록 SKILL.md 및 해당 참조 문서에 필요한 지침만 추가한다. 하위 역할도 내부 서술 필드는 영어를 기본으로 한다. 기존 피처 산출물은 일괄 번역하지 않는다. 원문 인용은 번역하지 않고 파생된 신규 내부 서술 값만 영어를 기본으로 한다.

### 7.2 언어와 계약 보존

1. 자연어 지시는 간결하고 명시적인 영어로 통일한다. `MUST`, `MUST NOT`, `ONLY IF`, `UNLESS` 및 기존 enum을 필요할 때 사용한다. 동의어·반복 서술은 합쳐도 필수 조건, 예외, 조건 간 AND/OR, 판정 순서, 의미 있는 사례와 반례는 유지한다. 한자 혼용·모델별 문법·임의 약어는 도입하지 않는다.
2. 역할별 관할, 탐색 범위, 출처 우선순위, REQUIRED/DELEGATED, material decision, convention 대조, 최소 차단 기준, 독립 판정, Round 2+ 종결 조건, DOC_GAP·사용자 결정 경계를 그대로 유지한다. 품질 개선을 명목으로 판정 완화/강화, 새 이슈 범주, 새 구현 권한을 도입하지 않는다.
3. `${PLACEHOLDER}`와 envsubst whitelist, 역할명, 파일 경로, enum, 스키마 필드, 기존 태그와 고정 리터럴의 생산자·소비자 계약을 유지한다. 이번 작업에서 명시적으로 대체하는 피처 Markdown 헤딩·slug·사용자 결정 태그·문서 인용은 ID/JSONL 계약으로 생산자와 소비자를 함께 전환한다. 실제 소스 경로·줄 범위 인용은 유지한다. 한국어 문자열이 기계 계약에 사용되면 보존한다. 순수 표시용 문자열을 영어화한다면 해당 문구를 찾는 mock·테스트·문서·비교 스크립트도 함께 갱신하되 기존 동작의 검증 강도는 유지한다.
4. 특히 최신 `[RULES RECHECK]`, `[IMPLEMENTATION CONTEXT]`, `[REFERENCE CODE]`, `[CHECK PLAN]`, `[OUTPUT CONTRACT]`, native dispatch marker와 `delivery` 필드·mode는 그대로 식별할 수 있어야 한다. `tests/delivery-compare.sh`와 스모크가 사용하는 한국어 마커·정규식·문구를 조사한다. 로그 전용 텍스트는 영어화 대상이 아니다. 같은 문자열이 모델 입력과 로그에 모두 사용되는 경우 계약과 사용처를 확인하고 필요할 때만 표시 문구를 분리한다.
5. 사용자 요구 원문, 확정 사용자 결정, 기존 코드 및 인용 원문, 사용자 제공 문서와 제품 문구는 번역하거나 축약하지 않는다. 사용자에게 전달할 `user_question`·`options` 등은 사용자의 언어에 맞춰 생성하고, 오케스트레이터의 원문 전달 계약을 유지한다. 보고·질문 언어를 영어로 강제하지 않는다. 한국어 사용자에게는 한국어를 유지한다.
6. 사용자 소유 `core_rules.md`, `conventions.md`, `WORKER_SKILLS` 원문은 강제 번역·요약·재작성하지 않는다. 설치가 보존하는 사용자 설정과 규칙 파일의 소유권을 유지한다. 코드 주석, 운영 로그, README 전체, references 전체(pitfalls.md 포함)는 일괄 번역하지 않는다.
7. 현재 프롬프트 조립 구조를 그대로 사용한다. 공용 프롬프트 엔진, 새 번역 런타임, 런타임 자동 번역을 도입하지 않는다. 공통 계약 검증과 TOON codec에 필요한 최소 의존성만 허용한다. 단순 영어화 또는 JSON compact 처리를 위한 별도 의존성은 도입하지 않는다.

### 7.3 전송 형식과 잔여 JSON 입력 공백 제거

| 입력/출력 | 최종 표현 |
|---|---|
| 오케스트레이터·디자이너 작성 후보 및 역할에 전달하는 규범적 피처 계약/부분 계약 | TOON |
| 계약 정본, 계약 지문, scope/unit 실행 projection과 lock | canonical JSON (내부 처리용) |
| 실행용 unit metadata 중 규범적 계약 payload와 중복되지 않는 JSON | compact JSON |
| `implementation-context.json`의 full 전달, 후속 fresh worker full 전달 | compact JSON |
| 구현 문맥 delta, native schema, app_server outputSchema, 기존 JSON 결과 protocol | 기존 형식 유지 (이미 compact인 것은 재처리하지 않음) |
| 사용자 원문, 사용자 결정의 질문·답, 코드·근거 인용, 사용자 제공 규칙 | 원문 보존 |

**TOON 전달 규칙.** 역할에 필요한 단계·현재 unit의 계약과 기존 계약상 필요한 의존 closure를 전달한다. 원문·필수 근거·공용 불변식을 누락하거나 요약하지 않는다. 신규 작성자는 공통 TOON 템플릿과 필요한 schema 정의를 받는다. 읽기 역할은 해당 역할의 계약 정의 및 payload를 받으며, 역할별 full schema/예시를 매 턴 반복 주입하지 않는다. 기존 세션 재사용과 fresh validator 경계를 존중한다. 동일 계약을 JSON과 TOON으로 두 번 넣지 않는다. 별도의 per-role TOON 문법, 임의 약어, 런타임에서 JSON/TOON을 번갈아 고르는 추가 압축 계층이나 자유형 자연어 fallback은 도입하지 않는다.

**잔여 JSON 공백.** 기준 `scripts/worker-invoke.sh`의 `unit_json="$(cat ...)"`, `context_text="$(cat ...)"` 사용처를 최신 HEAD에서 확인한다. `${UNIT_JSON}`의 규범적 unit 계약은 앞 절의 TOON으로 전달한다. 전환 뒤에도 별도로 필요한 실행 metadata가 JSON으로 남는 경우에만 해당 JSON 표현을 compact한다. 더 이상 필요 없는 `${UNIT_JSON}` 블록은 중복 전송하지 않고 생산자·소비자·envsubst whitelist를 함께 정리한다. `${IMPL_CONTEXT}`의 full 모드 및 후속 fresh worker full의 JSON 부분은 compact로 렌더링한다. 나머지 구조화 결과/스키마/delta는 기존대로 둔다.

1. 전송용 compact JSON은 기존 설치 전제인 `jq`를 우선 사용한다. 단일 유효 JSON 객체와 직렬화 성공을 확인하고 다중 JSON·빈 값·손상된 입력·모호한 입력을 `{}`로 대체하지 않는다. 실패 시 모델 호출 전 기존 오류 경로로 중단한다. 숫자·문자열·키·배열 순서·모든 fact를 유지한다.
2. 이미 저장한 `unit.json`, `implementation-context.json`, `context-updates.json`, manifest/lock 및 기존 canonical snapshot을 압축 명목으로 다시 쓰지 않는다. 정본 스키마 전환 자체에 필요한 최초 작성/투영은 별개다. `context_text`, `_WORKER_CONTEXT_SNAPSHOT`, 원본 SHA, `snapshot_sha`/`base_sha`/`target_sha` 및 fold 검증의 기존 의미를 유지하고 전송용 compact 문자열과 분리한다. 실제 native payload 해시는 실제 전송 원문에 기반하며 unit 계약 지문은 §6의 canonical 계약에 기반한다.
3. full/same/delta 선택은 기존 알고리즘과 안전 전제를 유지하되 fallback 비교 대상은 **실제로 전송할 compact full 블록의 바이트 수**로 바꾼다. mode 결정 사유 및 `delivery.context.bytes`는 최종 전송 표현에 맞춘다. 표현 차이로 선택된 mode가 달라질 수 있으나 세션·세대·압축·delta 유효성 경계는 변경하지 않는다.
4. 후속 fresh worker full에도 동일 렌더링을 적용한다. `[IMPLEMENTATION CONTEXT]`의 안내, 원본 파일 위치, 실제 코드 확인 의무를 유지한다. 구현 문맥은 승인된 계약의 정본이 아니다. 코드·일반 텍스트·참조 원문·사용자 규칙에는 compact 변환을 적용하지 않는다.
5. 기존 reference code 추출의 경로 안전성, 근거 범위, 인접/중첩 병합, key/sha 생략, 원문 archive, 캐시 및 출력 제한을 보존한다. heading 기반 선택만 ID 기반으로 교체한다. 새로운 reference cache나 원장을 만들지 않는다.

### 7.4 문맥 전달 모드와 템플릿 정합성

`prompts/worker-unit.md`의 `[IMPLEMENTATION CONTEXT]` 설명은 현재 블록이 `implementation-context.json`과 같다고 서술하지만, 최신 `worker-invoke.sh`는 full 외에 same(생략 안내)과 delta(변화분)를 전달한다. `worker-unit-fix.md`의 동일 블록 설명도 함께 대조한다.

영어 전환 시 실제 전달 계약에 맞춰 짧게 명시한다.

- `full`: 현재 `implementation-context.json`의 전체 의미를 보존한 compact JSON 표현.
- `same`: 직전 전달 문맥과 동일하다는 안내. 기억이 불확실하면 canonical 파일을 읽는다.
- `delta`: 직전 base 대비 완료 unit의 검증된 업데이트. 기존 remove→upsert 순서 및 `(kind, subject)` 키 의미를 유지한다. base가 불명확하면 canonical 파일을 읽는다.
- 위 색인은 source of truth가 아니며, 규범적 계약과 실제 코드 상태의 기존 우선순위를 그대로 유지한다. 어떤 모드도 직접 코드 확인·필수 계약·원문 읽기를 대체하지 않는다.

이 보완은 기존 런타임 동작 설명을 바로잡는 것으로, delta/fold/세션·범위 계약의 재설계가 아니다. 다른 최신 전달 안내에도 같은 종류의 명백한 불일치가 있다면 기존 구현을 기준으로 문구를 맞춘다.

### 7.5 관측과 비용 검증 범위

기존 `usage.jsonl`의 `delivery`/`prompt_bytes` 및 `tests/delivery-compare.sh`를 재사용한다. 변경된 실제 전달 표현 및 블록/mode 식별을 정확히 집계할 수 있게 필요한 범위에서 동기화한다. 신규 비용 원장, tokenizer 설치, 프롬프트 복사본 저장, 실측 도구, 토큰/비용 추정치를 추가하지 않는다. 무과금 fixture에서 구조 동등성, 중복 payload 제거, compact 전달 바이트 감소, TOON round-trip을 검증한다. TOON이 특정 중첩 구조에서 항상 더 작은 것은 아니므로 byte 차이는 token 절감의 증거로 과장하지 않는다. 실제 모델 토큰 수·비용·판정 감도·언어별 A/B 측정은 이번 피처의 범위와 완료 조건에서 제외한다.

## 8. 구현 단위, 계약 버전 및 이행

### 8.1 구현 순서

아래는 구현 순서와 응집 범위를 설명하며, 실제 작업 분할은 코드 의존성과 targeted test 가능성을 확인하여 기존 기능 단위 원칙에 맞춘다. 각각 별도 피처로 만들지 않으며 파일·레이어 단위로 지나치게 쪼개지 않는다.

1. **공통 계약 작성·수용:** schema/template, TOON codec, canonicalization, cross-reference·역할별 변경 검사, atomic acceptance, 원문·결정 원장 및 실행 projection을 연결한다. 기존 gate에 들어오기 전부터 잘못된 입력을 모델 0회로 거부할 수 있게 한다.
2. **합의·재개·실행의 ID 계약 전환:** Phase 0/impl-docs/SKILL 작성 경로, designer/validator 계약과 결과 참조, unit·scope·test, 합의/리뷰 지문, impact/gap/escalation/native/session/reapprove/restart, worker/reviewer/fixer 입력 및 reference extraction을 정본에 연결한다. 기존 승인·재개 불변식을 실제 실행 경로에서 검증한다.
3. **최종 역할 지시의 영어화와 잔여 전송 최적화:** 새 구조에 남는 모든 역할 프롬프트·동적 지시·모델용 schema 설명을 §7에 맞춰 번역/간소화한다. unit 계약 TOON 전달, 잔여 metadata 및 full implementation context의 compact 처리, full/same/delta 비교와 delivery 관측을 검증한다. 폐기 예정 Markdown 지침을 별도로 번역하지 않는다.
4. **구 Markdown 계약 경로 제거 및 통합 검증:** 신규 피처의 `request.md`, `design.md`, `implementation.md`, `approach.md`, `decisions.md` 생성·읽기·수정·해시·heading/slug·문서 diff·Markdown projection/fallback 및 중복 작성 지침을 제거한다. 신규 runtime은 하나의 정본 경로만 제공한다. 기존 로그·참조 자료·행동 지침을 삭제하지 않는다. SKILL/README/관련 references/설치/fixture를 최종 동작과 동기화하고 전체 무과금 smoke를 실행한다.

### 8.2 계약 버전

- 기준 main은 `VALIDATOR_CONTRACT_VERSION=23`, `REVIEWER_CONTRACT_VERSION=18`, `REVIEW_CHECKER_VERSION=4`다. 구조화 계약과 영어화의 최종 변경을 묶어 validator/reviewer 버전을 각각 최소 24/19로 갱신한다. 실제 HEAD가 더 높으면 해당 값에서 올린다. 같은 변경 묶음에 대해 번역 때문에 추가로 별도 버전 bump를 요구하지 않는다. 중간 산출물을 독립 배포하지 않는다.
- ID 참조 검증, 승인 cache, unit fingerprint 등 실제 검사/저장 형식이 바뀌는 경우 영향받는 checker/unit/checkpoint 등의 버전도 기존 정책에 따라 올린다. `REVIEW_CHECKER_VERSION`은 실제 checker 계약 변경이 있을 때만 갱신한다. 단순 영어 번역을 이유로 불필요하게 올리지 않는다. 의미와 형식이 그대로인 session/request/handoff 버전은 유지한다.
- 상수, JSON Schema의 `schema_version`, 고정 fixture, 설치 검사, 문서와 소비 경로를 일관되게 갱신한다. 구조화 참조로 옮기는 것과 기존 기대 verdict/category/action/안전성 수준 변경을 구분한다. 워커 프롬프트 및 결과 스키마 변경은 기존 `worker_contract_fingerprint`, 동적 지시와 native payload 변경은 기존 runtime/native skill/input fingerprint 정책으로 보호한다.
- 구버전 PASS/APPROVE, 미수용 native 요청, 워커 세션과 완료 checkpoint를 신규 계약으로 묵시적으로 승격하지 않는다. 기존 stale/mismatch/install 가드를 유지한다. 버전 변경에 따른 정상 무효화 외에 자동 초기화, 강제 재승인, 강제 fresh, 자동 재발행, 지문 조작을 추가하지 않는다.

### 8.3 진행 중인 피처

기존 legacy 피처의 일괄 변환/번역/마이그레이션은 작업 범위에서 제외한다. 기존 산출물은 보존한다. active runner/native pending 및 모든 worktree에 대한 install 가드를 유지한다. 이전 피처는 필요한 경우 기존 runtime에서 완료하고, 새 runtime에서 호환되지 않는 상태는 명시적으로 중단·안내한다. 구 승인·unit 완료 상태를 자동 승계하지 않으며, 이행이 필요한 경우 별도의 사용자 승인 및 재승인 절차로 다룬다. 이번 작업에서 이행 도구나 상시 Markdown 호환 경로를 추가하지 않는다. 자동 LLM 변환·두 정본 혼용·기존 산출물 파괴는 금지한다.

## 9. 검증 및 완료 조건

### 9.1 구조화 계약 및 기존 파이프라인 회귀

- [ ] DESIGN/IMPL 공통 템플릿이 실제 schema/codec으로 검증되고 TOON↔JSON round-trip이 의미 동일성을 보존한다. malformed TOON·중복 key·잘못된 길이·열·indent·타입·schema drift·Unicode/escape·empty/null/absent 회귀를 포함한다.
- [ ] 요구/설계/구현/결정/test/unit의 ID·참조·coverage·범위 오류 및 권한 위반을 LLM 호출 없이 차단한다. 실제 오류를 심은 반대 사례에서 실패하고 정상적인 DELEGATED/비범위/feature-local/순차 동일 파일 수정은 통과한다.
- [ ] 디자이너 변경 수용, 상위 문서 보호, 검증자 독립성, Round 2 origin, 사용자 escalation 0회 재호출 및 DOC_GAP의 제한적 재개가 기존 계약과 일치한다.
- [ ] TOON 표현/JSON key order만 변경되면 지문이 동일하고 의미 있는 계약 수정은 적절한 PASS/unit/review에 영향을 준다. unrelated unit, 공용 의존성, 사용자 영향 확정, stale native pending, session resume, review/reapprove cache 및 오류 중 atomic recovery를 검증한다.
- [ ] 원문과 사용자 결정의 append-only·권한 보호, scoped requirement amendment, 변환 실패 후 정본 보존을 검증한다. scope/unit projection이 있으면 별도 수정으로 승인 우회가 불가능하다.
- [ ] argv 전달/환경 격리·nested smoke/실제 코드 실패를 각각 검증한다. 오케스트레이터 또는 하네스 테스트 계약 오류에 worker retry가 소모되지 않으며 실제 구현 실패의 기존 수정 경로는 정상 동작한다.
- [ ] 신규 피처 경로에서 피처 계약 Markdown을 생성하거나 파싱하지 않는다. 제거 대상 코드에 대한 참조를 확인하고 설치 및 README/역할 지침과 런타임이 일치한다.
- [ ] 기존 전체 무과금 smoke 및 install smoke를 새 계약에 맞춰 실행하고 실패 0을 확인한다(§9.3 통합 실행). 단순 삭제나 assertion 완화로 기존 의미 회귀를 제거하지 않는다. 실모델 감도 회귀 및 운영 모델 token 비교는 이번 작업에서 실행하지 않는다.

### 9.2 영어화 및 표현 동등성 검증

- 역할별 템플릿/동적 지시/모델용 schema 설명을 실제 기준 HEAD와 대조한다. 필수 조건, 예외, AND/OR, 입장 조건, 출처 우선순위, 관할, 라운드 정책, 플레이스홀더, 기계 리터럴의 보존을 확인하고 번역 누락과 의도된 원문 예외를 구분한다.
- 모든 지원 역할·backend·라운드의 렌더링을 mock으로 검증한다. 최신 native wrapper, conventions 전달, full/same/delta, reference 생략/원문 archive, 후속 fresh worker 문맥, 수정자 검사 계획, output schema의 의미와 식별자를 유지한다. 규범적 계약이 TOON으로 한 번만 전달되고 승인 JSON 또는 폐기한 Markdown과 중복 전달되지 않는지 검증한다.
- 최신 `tests/validator-cases`, `tests/reviewer-cases`, `tests/worker-cases`의 기대 verdict/category/action 및 material/local 판정 경계를 유지한다. 구조화된 입력·결과 참조·버전·기계 리터럴의 불가피한 동기화는 허용하지만 판정 완화는 금지한다. 실모델 회귀는 이번 피처에서 실행하지 않는다.
- 잔여 JSON fixture에 내부 문자열 공백·이스케이프·Unicode·중첩 객체·빈 배열·숫자·잘못된 JSON·다중 JSON·중복 key·잘못된 타입을 포함한다. canonical 원본과 기존 snapshot SHA 보존, 의미 동등성, 유효한 비압축 입력의 전송 바이트 감소, 실패 입력의 모델 0회 중단을 확인한다. 중복 key 등 손실 가능성이 있는 입력을 조용히 정규화하지 않는다.
- 실제 compact full 전송 바이트 기준으로 후보 선택이 이뤄지는지 확인한다. 영어 지시와 전송 크기가 달라져 분기 경계가 바뀌면 fixture 크기를 조정하여 full/same/delta 및 안전상 full 강제 경로를 계속 검증한다. canonical snapshot/fold/세션 사슬/원본 파일 및 지문 보존 검사를 약화하지 않는다.
- `tests/delivery-compare.sh`가 새 계약 payload와 영어화된 표시 문자열에서도 필요한 블록 및 기존 mode를 정확히 집계하는지 검사한다. 비교 실험이나 운영 모델의 토큰/비용 A/B는 실행하지 않는다.

### 9.3 무과금 통합 회귀

아래는 기준 HEAD의 주요 검증 경로다. 실제 최신 테스트 파일명·분리 구조를 확인하고 해당 경로에 맞춰 실행한다. 기존 테스트의 안전성·의미 assertion을 유지하고, 새 입력 표현에 맞추어 fixture/파서를 전환한다.

| 검증 범위 | 기존 테스트 / 기준 |
|---|---|
| Unit 문맥과 재개, full/same/delta, compact fallback | `tests/smoke-native-worker.sh`, `tests/smoke-implementation-units.sh`, `tests/smoke-unit-contract.sh` |
| Native 수용/미수용·가드·압축·세대 교체·fresh 후속 | `tests/smoke-native-worker-guards.sh`, `tests/smoke-native-worker-rotation.sh`, `tests/smoke-native-background-capture.sh`, `tests/smoke-native-bridge.sh`, `tests/smoke-native-pipeline.sh` |
| reference code·검사 계획·후속 gate | `tests/smoke-reference-code.sh`, `tests/smoke-check-plan.sh`, `tests/smoke-verification-gates.sh` |
| 합의 지문·독립 검증·review 출력·app_server | `tests/smoke-consensus-fingerprint.sh`, `tests/smoke-consensus-isolation.sh`, `tests/smoke-review-output-contract.sh`, `tests/smoke-codex-app-server-pipeline.sh` |
| 배포·버전·의존성·설치 보호 | `tests/install-smoke.sh`, runtime loader 및 실제 설치 경로 |

전체 무과금 스모크는 `bash tests/run-smokes.sh`로 실행한다. 병렬도는 환경에 맞게 선택하고 최신 분리·실행 순서 최적화를 유지한다. 기존 NTFY 격리와 실모델 호출 금지 정책을 지킨다. 실패를 assertion 완화, fixture에서 결함 제거, gate 우회, 검증 단계 삭제 또는 모델 추가 호출로 해결하지 않는다. 회귀 사례는 가능한 경우 결함이 있는 구현에서 실제 실패함을 먼저 확인한다.

## 10. 범위 제외 및 최종 보고

- 추가 모델 호출/에이전트/합의 라운드, 모델·effort·backend·라운드 한도·worker session 회전 상한 변경은 제외한다. 기존 fast/unit/risk check 실행 순서, 후속 단계 세션 경계, 수정자 검사 계획, 변경 소유권, stale request 방어를 보존한다.
- 이미 완료된 full/same/delta, reference cache, compaction/epoch 처리, native schema compact 전송, delivery telemetry를 재구현하지 않는다. 참조 범위 확장, fact 요약/필터링, 사용자 규칙 압축, 범용 프롬프트 엔진, 무관 리팩터링을 제외한다.
- 한자 혼용, 모델별 tokenizer 측정·튜닝, 토큰/비용 실측, 언어별 A/B, 유료 감도 회귀, 전체 문서/로그/주석 번역, 기존 피처의 마이그레이션을 제외한다.
- `README.md`, `SKILL.md`, 관련 references는 새 계약·권한·영어 정책·사용자 언어 예외·버전/업그레이드 영향·실제 전달 형식/full/same/delta에 필요한 범위만 변경한다.

완료 보고에는 변경된 파일·계약 구조, 제거된 Markdown 의존 경로, 역할별 판정 규칙의 보존 및 번역 예외, 변경된 계약 버전과 업그레이드 제한, 유지된 선행 구현 및 합의/재개 규칙, 실제 수행한 무과금 회귀 결과, 미실행 실모델 회귀와 미측정 토큰·비용을 포함한다. 실제 판정 동등성이나 토큰 감소율을 입증했다고 주장하지 않는다.

비목표: 모든 자연어 의미를 기계가 자동 이해하는 것, 검증자 제거, 모든 실패의 자동 귀책 판정, 코드 스타일·diff 일치 강제, 피처 Markdown의 JSON 복제본을 유지하는 것. 자연어는 필요한 의미를 표현하는 값에 한정하고, 계약의 구조·참조·권한·변경·실행 판정은 기계가 소유한다.
