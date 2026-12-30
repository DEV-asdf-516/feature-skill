# Phase 0 — 초기화 + 설계 계약 작성

> feature 스킬 참조 문서(`SKILL.md` 에서 분리한 원문). 읽는 시점: 피처 최초 진입, `NEED_DOCS(DESIGN_MISSING)` 반환 직후, 그리고 request.txt·계약 초안(request·design 절)을 쓰거나 고치기 직전. 아래 "구현 계약 작성" 은 `references/impl-docs.md` 다.

## 설계 시작 절차

1. 러너가 지정한 worktree에서만 작업한다. `.agent-work/request.txt`에 사용자 원문을 처음 한 번 그대로 적는다. 외부 입력으로 준비된 초안도 같은 경로와 검사를 적용한다. 원문·권한·결정이 불분명하면 기존 원장과 이벤트를 대조한 뒤 한 번만 질문한다. SPEC_DOCUMENT 인용은 파일을 직접 확인한다.
2. `conventions.md`가 있으면 작성 직전에 처음부터 끝까지 직접 Read한다. 사용자 지목 선례·실제 진입점에서 소비처까지 확인하고 규칙을 인용 코드와 대조한다. 요구가 정한 것과 프로젝트에서 확인한 사실만 확정한다. 설계를 직접 정하거나 고칠 때는 이 파일의 3번·4번 전체를 읽고 근거를 대조한다. 요구 변경·기존 결정 수정은 2번 절차를 먼저 읽는다.
3. 새 초안은 `templates/feature-contract.toon` 형식을 따른다. 실제 feature_id와 현재 schema_version을 쓰고 stage DESIGN으로 `request`(SRC, REQ, amendments)와 `design`(DES, 관찰 가능한 AUTOMATED/MANUAL AC)만 담는다. 각 REQ의 출처, DES의 요구·결정·근거 연결을 확인한다. 삭제 요구는 사용자와 처리 방법을 정하고 MANUAL로 둔다. 구현·방식·unit은 설계 합의 뒤에 쓴다.
4. `.agent-work/contract-draft.toon`을 준비한 뒤 원래 러너 명령을 다시 실행한다. 정본을 직접 편집하지 않는다. 입력 오류·재개·설치 문제는 아래 해당 절차와 러너의 다음 지시를 따른다.

## 구현 전 근거 확인

- 초안 직전 worktree의 `conventions.md`가 있으면 Read로 전문을 다시 읽는다. DEC마다 사용자 근거와 선례, 적용 규칙, 실제 생산자·소비자 경로를 확인한다. 지정 선례와 규칙이 충돌하면 규칙을 우선하며 새 제품 판단은 묻는다.
- 구현 결정을 직접 작성·수정할 때 이 파일의 3번·4번을 읽는다. 같은 현재 문맥에서 방금 확인한 동일 원문은 재사용할 수 있지만 압축·재개·수정·불확실성이 있으면 재조회한다. 이 예외는 conventions 재대조에는 적용되지 않는다.
- 파일 존재·줄 범위만으로 런타임 동작을 판단하지 않는다. 실제 사용 심볼·전이 의존성·대상 환경·필수 등록 및 테스트 경로까지 확인한다. 환경 의존 주장이나 근거가 갈리면 4번 D의 근거 경로 표를 적용한다.

## 사전 조건

1. 프로젝트 설정 `config.sh` — 공용 런타임이면 원본 저장소의 `.claude/feature/config.sh`(피처 worktree 안의 사본은 읽지 않는다), 프로젝트 사본이면 `<skill_dir>/config.sh` — 의 역할별 `*_MODEL`·`*_EFFORT`·`TEST_CMD`·`LINT_CMD`가 실제 환경과 일치. 빈 값이나 `CHANGE_ME`가 남으면 가드가 실행 거부(공용 런타임은 빠진 이름과 줄을 옮겨 올 템플릿 경로를 함께 알린다). 선택 검사는 `references/pipeline-contracts.md`. 이 interactive 오케스트레이터 세션(계약 초안 작성)의 모델은 `config.sh` 로 제어되지 않는다 — `DESIGN_REVISION_MODEL` 은 검증자가 BLOCK 한 계약 candidate 를 고치는 하위 실행(child DESIGNER)에만 쓰인다.
2. `claude`, `codex`, `jq`, `uuidgen`, `envsubst` 설치·로그인. native Agent 역할은 `.claude/settings.json` 의 훅 등록(`feature_native_agent.sh` 등)이, Codex 편집 역할은 프로젝트와 `.codex/hooks.json` 의 신뢰가 있어야 한다. 피처 계약 명령은 설치된 Rust 런타임(`<skill_dir>/bin/feature-contract`)이 backend 와 무관하게 맡는다(없거나 손상되면 러너가 `RUNTIME_ARTIFACT_INVALID` 로 멈춘다).
3. 저장소 루트에서 실행. `.agent-work/`는 `.gitignore`에 등록돼 있다(`WORK_DIR` 을 바꿨어도 필요하다 — 런타임 결속이 늘 `.agent-work/runtime.json` 에 있다).
4. 공용 런타임이면 프로젝트를 한 번 준비해 둔다: `feature-skill init`(없는 파일만 만들고, 끝에 사용자가 할 일을 출력한다). 준비 상태는 저장소 안에서 `feature-skill status` 로 본다(읽기 전용). 준비하지 않은 프로젝트는 `PROJECT_PATH_INVALID` 로 멈춘다.

**`<skill_dir>` 정하기.** 공용 `/feature` 로 들어왔으면 진입 문서대로 피처 id 를 먼저 정하고 `feature-skill entry --feature <id>` 가 낸 `skill_dir=` 을 쓴다(명령이 PATH 에 없으면 진입 문서에 적힌 절대 경로로 부른다). 새 피처는 지금의 기본 버전, 이미 있는 피처는 결속된 버전이 나온다. 새 피처는 첫 실행에서 그 버전에 결속되고, 이후 공용 런타임을 업데이트해도 끝까지 그 버전을 쓴다(`references/pipeline-contracts.md` 의 "런타임 배치 · 버전 결속").
버전 디렉터리는 읽기 전용이다. 프로젝트의 파일(설정·스펙·메모)을 그 안에 쓰지 않는다. 새 피처는 원본 저장소에서 시작한다 — 다른 피처의 worktree 안에서는 거부된다.

## 계약 파일 — 무엇을 누가 쓰는가

- `.agent-work/request.txt` — 사용자 요구 원문. 오케스트레이터가 최초 1회 쓴다. 이후 불변이다(바꾸면 `REQUEST_SOURCE_CHANGED`).
- `.agent-work/contract-draft.toon` — 오케스트레이터가 쓰는 계약 초안(TOON). 형식·필드는 `<skill_dir>/templates/feature-contract.toon`(예시가 든 템플릿 — 그대로 내면 `ID_FEATURE_MISMATCH` 로 거부된다)을 따른다. 새 피처의 초안은 `schema_version: 2` 다(규칙: `references/pipeline-contracts.md` 의 "계약 문서 버전"). 러너가 다음 실행 시작 때 검사·수용해 정본으로 만든다. 거부되면 `CONTRACT_DRAFT_INVALID` 와 `contract-draft.rejection.json` 진단이 나오고 초안은 그대로 남는다.
- `.agent-work/feature-contract.json` — 정본(canonical JSON). 러너만 쓴다. 고치려면 `feature-run.sh --feature <id> --contract-draft` 로 초안(+ 기준 sha `contract-draft.base`)을 받아 고친 뒤 재실행한다. 직접 고치면 `CONTRACT_TAMPERED`.
- `.agent-work/decisions.jsonl` — 사용자 결정 원장(append-only). 러너가 멈추며 물은 질문의 답은 `--apply-decision` 또는 `--record-decision`으로 기록하고(`references/exit-states-resume.md` 의 "사용자 답 기록"), 최초 정본 수용 전의 초기 요구 확인은 설계 원장에 원문으로 기록한다. 정본 수용 이후 새 제품 질문은 질문 전에 PARENT_QUESTION으로 등록하고 실제 답·후보·계획을 처리한다(직접 append 금지). DISPOSITION 줄(디자이너·수정자 처분)은 러너가 붙인다. 기존 줄을 바꾸면 `DECISION_JOURNAL_TAMPERED`.
- 계약의 자연어 값(statement·contract·behavior 등)은 Concise English 로 쓴다. 사용자 원문(`verbatim`)·결정 질문/답·코드 인용은 원문 그대로 둔다.

## Phase 0 — 초기화 + 계약 작성 (오케스트레이터)

1. **피처 식별자를 정하고 러너를 `--feature <id>` 로 한 번 실행해 전용 worktree 를 먼저 확정한다.** id 는 영숫자·`._-`(예: `018`, `order-cancel`). 러너가 branch `feature/<id>` 와 worktree `<저장소 옆>/<repo>-feature-<id>` 를 id 로 결정론적으로 정하고, 없으면 원본 working tree 의 현재 상태(미커밋 tracked 변경·untracked 파일 포함, gitignore
   파일·`.agent-work` 제외)를 bootstrap 커밋 없이 snapshot tree 로 옮겨 만든다. 원본의 branch/HEAD/index/working tree 는 읽기만 한다. 이후 `request.txt`·계약 초안·원장·`.agent-work`(리뷰·세션·로그)·워커·리뷰어·수정자는 전부 **그 worktree 안에서만** 다룬다.
   첫 실행은 정본·초안이 없으므로 `NEED_DOCS(DESIGN_MISSING)`(exit 3)로 즉시 돌아온다 — 정상이며, 로그의 `피처 worktree: <경로>` 줄과 `DESIGN_MISSING` 안내가 절대 경로를 알려 준다. 같은 피처의 계속이면 같은 `--feature <id>` 로 다시 실행하면 기존 worktree 와 그 안의 `.agent-work` 를 그대로 이어서 쓴다(중복 생성 없음, 세션 이어가기가 캐시 절감의 핵심).
   같은 worktree 에서 피처를 처음부터 다시 시작할 때만 `--new`를 붙인다(이전 산출물은 `.agent-work/archive/<이름>/`으로 `mv`, 삭제 금지). 부트스트랩이 거부되는 경우(원본에서 러너가 실행 중, dirty submodule, snapshot 도중 원본 변경)는 exit 1 이며 사유를 사용자에게 보고하고 원인이 해소된 뒤 재실행한다
   — 다른 방법으로 우회하지 않는다. `.agent-work` 에 구 Markdown 계약 문서만 있는 이전 런타임의 피처는 `LEGACY_FEATURE_CONTRACT` 로 멈춘다(자동 변환 없음 — 이전 런타임으로 끝내거나 `--new`).

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id>          # 처음이든 재실행이든 항상 이 형태
bash <skill_dir>/scripts/feature-run.sh --feature <id> --new    # 같은 worktree 에서 피처를 처음부터 다시
bash <skill_dir>/scripts/feature-run.sh --feature <id> --contract-draft   # 정본을 TOON 초안으로 받기(읽기 전용, 모델 0회)
bash <skill_dir>/scripts/feature-run.sh --feature <id> --contract-draft --replace-draft   # 쓰지 않을 초안이 남아 있을 때: contract-drafts/ 로 보관하고 새로 받기(손으로 옮기지 않는다)
bash <skill_dir>/scripts/feature-run.sh --feature <id> --new-review-attempt   # REVIEW_OUTPUT_INVALID 로 멈춘 리뷰만 새 attempt 로 다시(사용자 승인 뒤, 유료 리뷰 1회 이상) — 그 외 상태에서는 효과 없음
```

2. 사용자 요구 원문을 `<worktree>/.agent-work/request.txt` 에 그대로 기록한다. 초안의 `request` 절에서 원문 문장·스펙 문서를 `sources`(SRC — `verbatim` 은 원문 그대로)로, 해석한 범위를 `requirements`(REQ — `BEHAVIOR`·`CONSTRAINT`·`NON_GOAL`(명시적 제외), 각 `source_refs`)로 적는다. 스펙 폴더(`<저장소>/.claude/skills/feature/specs/feature_<번호>/` — 런타임이 아니라 프로젝트의 파일이다)에 문서·이미지가 있으면 전부 읽어 반영(SRC `SPEC_DOCUMENT`).
   **모호하면 추측 대신 사용자에게 질문**하고 최초 정본 수용 전의 초기 답만 원장에 USER_DECISION 원문으로 기록한다. 수용된 정본이 있는 경우 PARENT_QUESTION 등록부터 시작한다 — `{"type":"USER_DECISION","id":"UD-001","scope":"design","question":"<질문>","answer":"<답>","source":{"kind":"ASK_USER_QUESTION"},"recorded_at":"<시각>"}`(Phase 0 의 요구·설계 질문은 항상 `scope` `design`). 결정에 기대는 레코드는 `user_decision_refs` 로 그 UD 를 참조한다.
   **요구가 나중에 바뀌거나 추가되면**(impl 합의·워커·리뷰 도중 포함) `request.txt` 를 고치지 않는다 — 변경을 지시한 사용자 결정을 scope=design USER_DECISION 으로 append 하고, `--contract-draft` 초안의 `request.amendments` 에 AMD 레코드를 더한다: 날짜·`user_decision_ref`·`adds`/`supersedes`(무엇을 추가·대체하는가)·`affected_subjects`·`excluded_subjects` — **어느 옛 규칙을 어느 범위에서 대체하는가(명시적 예외 포함)** 를 적는다(예:
   "환불 승인·취소 승인 요청 Slack 에도 사유 표시. 원 요구 '접근 권한 요청만 사유 표시'를 이 두 유형에 한해 대체. 리마인드 알림은 제외"). 그 뒤 design(필요하면 implementation·approach) 절을 갱신한다. design 검증자는 이 두 근거(amendment + scope=design 결정)가 함께 있을 때만 뒤 요구를 그 범위의 기준으로 읽는다. request 절은 설계 합의 통과 때 동결된다 — 그 뒤 REQ 추가는 amendment 경로로만 받는다.
3. 초안 `design` 절(stage `DESIGN`): `contracts`(DES — 목표·API/데이터 계약·에러·동시성·불변식, 각 `requirement_refs`·`basis_refs`·근거 `evidence`), `acceptance`(AC — 관찰 가능한 시나리오, `AUTOMATED`/`MANUAL`). 비범위는 REQ `NON_GOAL` 이다. 요구에 기존 파일의 실제 삭제가 필요하면 편집 역할이 할 수 없으므로 이 단계에서 수행 계획을 사용자와 정해 `MANUAL` AC 로 둔다(절차: `references/impl-docs.md` 의 "파일 삭제가 필요할 때"). 갈리는 설계 판단은 옵션을 제시해 사용자 결정을 받는다. 아래에서 `.agent-work/…` 는 항상 피처 worktree 안의 경로다. **계약 작성 직전 conventions 재대조.**
   러너는 `NEED_DOCS`(`DESIGN_MISSING` / `IMPL_DOCS_MISSING`) 로 돌아올 때 conventions 본문을 출력하지 않고 `[SKILL REFERENCE]` 줄의 `[CONVENTIONS]` 뒤에 **그 worktree 의** `conventions.md` 경로만 붙인다. 세션 첫 프롬프트에 주입된 원본 conventions 가 아니라 snapshot 된 worktree 사본이 기준이다. **초안을 쓰기 직전에 그 파일을(파일이 존재하는 경우) Read 도구로 처음부터 끝까지 직접 읽는다.** `conventions.md` 는 선택 파일이다 — worktree 에 없으면 `[CONVENTIONS]` 경로가 붙지 않으며, 읽기·대조 없이 그대로 진행한다. 세션 기억이나 전에 읽은 내용으로 쓴 계약은 대조 없이 쓴 계약이다.
   계약을 쓰기 전에 읽은 규칙과 대조해 적용 규칙을 골라 레코드에 명시 반영한다(명시적 convention 이 직접 요구한 방식은 material decision 이다 — 워커 재량으로 남기지 않는다. 근거는 conventions 의 줄 범위를 `evidence` 로 인용한다). 적용 규칙이 없으면 계약에 억지로 적지 않는다.
   적용 conventions 의 절 번호만 나열하고 실제 대조를 생략하지 않는다 — 나열은 준수의 증거가 아니며, 검증자는 계약 결정이 명시 규칙과 직접 충돌하면 동작이 같아도 `DIRECT_MISMATCH` 로 막는다(design·impl 검증자 모두 conventions 본문을 받는다).
   초안을 쓴 뒤 러너를 재실행하면 수용 → design 합의로 간다. 수용 거부(`CONTRACT_DRAFT_INVALID`)면 진단(규칙 코드·pointer·ID)대로 고친다.
4. **material decision 확인 세 가지 + 근거 경로 — design·implementation·approach 절 공통.** 계약에 material decision(아래 "구현 계약 작성" 3번의 정의)을 적기 전에 그 결정에 한해 세 가지(A·B·C)를 확인하고, 결정이 기대는 사실의 위치를 남긴다(D). 목적은 계약을 상세하게 만드는 것이 아니라 **잘못된 material 계약이 워커까지 내려가지 않게 하는 것**이다.
   모든 문장에 출처 표를 붙이거나 조사 보고서를 쓰지 않는다 — 확인 결과는 필요한 계약과 최소 근거(줄 범위 `evidence` 한두 개)만 남기고, 사소한 helper·지역 변수·동일 의미의 표현 차이는 지금처럼 워커에게 위임하며(`REQUIRED`/`DELEGATED` 구분 불변), 저장소 전체를 무차별 탐색하지 않는다.
   - **A. 요구 출처.** 신규 동작·정책·계약은 사용자 요구 원문(`request.txt` 의 SRC), 확정된 사용자 결정(원장의 USER_DECISION), 기존 필수 계약(명시적 convention, 이번 변경이 직접 건드리는 기존 코드의 계약) 중 하나에서 도출돼야 한다(레코드의 `basis_refs`·`requirement_refs`·`user_decision_refs` 로 잇는다). "다른 기능이 같은 처리를 한다" 는 새 요구의 근거가 아니다(예:
     필드 하나를 추가하는 요구에, 요청이 없는데 다른 엔티티가 그렇다는 이유로 변경 이력 기록까지 넣는 것). **구현에 필수적인 기술 변경**(새 필드를 위한 컬럼·migration·DTO·매핑, 요구된 동작이 거쳐야 하는 기존 경로의 수정)과 **새 제품 동작**(사용자에게 관찰되는 기능, 새 영속 기록·이력, 새 알림·권한 규칙)을 구별한다
     — 전자는 그대로 쓰고, 후자는 근거가 없으면 임의로 확정하지 않고 계약에서 뺀다. 그 동작 없이는 요구를 구현할 수 없거나 사용자 선택에 따라 결과가 실제로 갈릴 때만 질문한다(있으면 좋을 것 같다는 이유로 묻지 않는다).
   - **A-2. 사용자가 지목한 선례는 관련 경로를 끝까지 확인한다.** 요구(request.txt·스펙 문서·사용자 결정)가 "기존 X 구조를 참고하라" 처럼 기존 구현을 지목했으면, 설계를 시작하기 전에 그 선례에서 이번 변경과 관련된 구현 경로(진입점에서 저장까지 실제로 거치는 층)를 열어 선례가 같은 문제를 어떻게 푸는지 먼저 확인한다 — 진입점 한 층만 보고 나머지를 요구사항에서 새로 설계하지 않는다.
     참고는 복제가 아니다: 사용자가 명시적으로 재사용·동일 구조를 요구한 부분과 conventions 가 정한 것만 고정이고, 그 밖의 차이는 요구사항과 기존 코드로 판단할 수 있으면 직접 정한다(선례와 달라진 material 결정에는 `reason` 을 한 줄 남긴다). 그렇게 판단할 수 없는 중요한 설계 결정만 사용자에게 묻는다. 계약의 필드(동시성·제어 흐름 등)를 채우는 것이 목적이 아니다 — 선례가 더 단순하게 푸는 문제에 그 필드를 채우려고 새 분기·잠금·타입을 만들지 않는다.
   - **B. 컨벤션 대조.** 위 3번의 worktree `conventions.md` 를 기준으로, 이 material decision 에 적용되는 명시 규칙을 실제로 대조한다. 기존 코드의 관례와 명시적 convention 이 충돌하면 **convention 이 우선**이다(기존 코드를 precedent 로 인용해 convention 과 다른 구조를 REQUIRED 로 정하지 않는다). 근거로 인용하려는 줄 범위도 대조 대상이다 — 그 코드에 규칙 위반이 있으면 워커가 그대로 복제하므로, 위반 부분을 뺀 범위만 `evidence` 로 인용하거나 규칙을 따르는 형태를 `contract` 에 직접 적는다. material decision 이거나 convention 이 명시로 고정한 구현 계약(구조·책임 배치·타입 경계 등)에 해당하는 규칙만 계약에 반영하고, 스타일 수준의 규칙은 워커가 conventions 를 직접 받으므로 옮겨 적지 않는다.
   - **C. 실제 코드 경로.** 변경 대상으로 적는 기존 함수·쿼리·서비스는 그 **직접 호출부와 직접 피호출부**(한 단계)를 열어 본 뒤에 적는다. 기존 repository/service/helper/query 경로와 책임 배치를 확인하고, 변경이 그 호출 경로 전체에 반영되는지 확인한다 — "X 는 변경 불필요" 같은 문장은 X 의 호출 관계를 확인한 뒤에만 쓴다(예:
     공용 쿼리를 고치면서 그 쿼리를 함께 부르는 다른 조회 메서드를 놓친 채 "그 조회는 변경 불필요" 라고 적는 것). 그때 호출 관계만이 아니라 **결과 생산자 → 반환값 → 소비자**를 함께 본다: 직접 호출부·피호출부가 이미 계산·판단해 반환하거나 넘겨주는 값(변경 항목 목록, 판정·분류 결과, 조회 결과 등)이 있고 그 값으로 필요한 결과를 만들 수 있으면, 같은 판단·계산을 다시 하도록 적지 않고 그 값을 받아 쓰는 경로를 `REQUIRED` DEC 로 적는다(예:
     변경 로그 서비스가 변경 항목 목록을 이미 반환하는데 알림 조립 쪽에서 같은 필드 비교를 다시 하도록 적는 것 — conventions 에 "이미 계산한 결과를 다시 계산하지 않는다" 류 규칙이 있으면 그 위반이다). 이 확인은 지금 적으려는 material decision 의 직접 경로에 한한다 — 전역 코드 감사나 증거 표를 만들지 않으며, 기존 반환값으로 필요한 결과를 만들 수 없으면(의미·시점·범위가 다름) 새 계산을 그대로 적는다.
     변경 파일·같은 모듈·직접 의존에서 시작해 `impl-docs.md`의 “구현 계약 작성” 2번에 따라 같은 책임의 기존 구현을 찾는다. 검증자는 계약의 사실 주장을 독립적으로 대조한다.
   - **D. 근거 경로.** material decision 의 성립이 기존 사실 하나에 달려 있으면, 그 사실을 실제로 연 자리를 그 레코드의 `evidence`(`{kind, path, start_line, end_line, fact}` — 저장소 상대 경로·줄 범위, 한두 개)로 남긴다. 검증자는 그 자리를 열어 대조하고, 러너의 수용 검사기는 경로가 worktree 안의 실제 파일이고 줄 범위가 파일 안인지 확인한다(EVIDENCE 규칙 — design 절에도 적용). 무엇을 여는가:

     | 결정이 기대는 것 | 근거로 여는 것 |
     |---|---|
     | 기존 타입 사용 | 그 타입의 실제 정의·지원 메서드 |
     | 기존 메서드 재사용 | 시그니처·호출 계약(직접 호출부 포함) |
     | 외부 API·라이브러리 기능 | 설치된 버전의 정의(타입 선언·소스)와 이 저장소에서 그 기능을 직접 쓰는 곳 |
     | 영속 컬럼·스키마 변경 | 마이그레이션과 그 컬럼의 매핑 설정(코드 생성·타입 변환 규칙이 있는 빌드·설정 파일 포함) |
     | 프레임워크 설정 의존 | 실제 설정 파일 |
     | 컨벤션 적용 | 명시 규칙의 위치와 그 규칙을 적용할 대상 코드 |
     | 파일 변경 범위 | 그 결정 때문에 직접 바뀌는 설정·코드 파일 — 그 IMP 의 `changes` 에 넣는다(범위 projection 의 원천) |
     | 만들거나 바꾸는 요소의 필수 경로 | 저장소 구조·규칙상 그 요소를 등록·내보내기·연결하는 자리(모듈 선언·index·레지스트리·라우트·DI 등록)와 규칙이 요구하는 테스트 자리 — 이미 있든 새로 만들든 같은 unit 이나 앞 unit 의 `changes` 에 넣는다 |
     | 대상 시스템의 런타임 동작(쿼리 계획·제약 적용·fixture 허용·라이브러리·엔진 동작) | 대상 환경(엔진·버전·설정)과 그 주장이 기대는 입력(스키마·데이터·쿼리·fixture)에서 본 관찰, 또는 그 환경·입력으로 도는 저장소 테스트 — 다른 환경·입력의 결과는 대상과 같음을 보인 뒤에만 쓴다. 확인하지 못했으면 미확인 주장과 필요한 판단으로 적고 REQUIRED 결정·INVARIANT 의 근거로 쓰지 않는다 |

     계약이 타입·메서드 시그니처·API·라이브러리 기능을 가정하면 정의와 직접 사용 경로를 둘 다 연 뒤에 적는다. **검사기가 증명하는 것은 경로와 줄 범위가 있다는 것뿐이다** — `fact` 가 그 줄의 실제 내용과 맞는지, 그 API 가 계약대로 동작하는지는 증명하지 않는다.
     열어 봐도 확정할 수 없는 사실은 확정된 것처럼 적지 않는다. 구현해 봐야 아는 라이브러리 문제는 워커의 DOC_GAP 과 테스트가 다루고, 프로젝트가 미리 검사할 수 있는 것은 `CONTRACT_PREFLIGHT_CMD`(선택 — `references/pipeline-contracts.md` 의 "프로젝트 계약 preflight")에 둔다.

     표를 채우는 것이 목적이 아니다 — 그 결정이 그 사실에 기댈 때만 남기고, 별도 조사 보고서·추가 검증 라운드를 만들지 않는다. 예: 새 컬럼의 코드 타입이 빌드 설정의 타입 변환 규칙(컬럼 이름 패턴)으로 정해지는 저장소에서 그 설정을 열지 않고 규칙에 맞지 않는 이름을 정하면, 워커는 구현 중에 범위 밖 설정 파일 때문에 멈춘다(DOC_GAP).


### 정책 정합성과 사전 기술 확인
질문을 만들기 전에 기존 REQ·DES·AC·IMP·필수 DEC·TST와 연결된 사용자 결정, 직접 영향 unit을 함께 대조한다. 하나의 정책은 일관된 한 선택으로 묶는다. 기존 외부 계약을 바꾸는 경우 충돌 문구와 영향받는 검사 전체를 밝혀 디자인/요구 변경 절차를 이용한다. 내부 방식만 정하는 것은 impl 결정이다. 제공자 설치 버전·옵션의 실제 기능, 대표 입출력 크기와 테스트 전제를 명세 확정 전에 가능한 범위에서 검증하고, 미검증 전제는 표시한다. 실제 로컬 앱 데이터·인증·서비스를 사용하는 실험은 하지 않는다. 환경 경로를 준수하는 비부작용 로컬 도구는 `scripts/feature-probe.sh -- <명령> ...`로 실행한다. 임시 HOME·XDG·cwd에서 실행하며 실제 계정 변수는 상속하지 않는다. 고정 절대 경로나 외부 부작용이 있는 프로그램에는 격리 보장이 없으므로 해당 프로브를 수행하지 않는다.
