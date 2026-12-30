# 디렉터리 구조

파일별 역할이다. 테스트 파일은 [testing.md](testing.md)에 있다.

## 설치된 런타임과 프로젝트

이 저장소의 커밋 하나가 버전 디렉터리 하나로 설치된다. 저장소의 다른 항목(`current`, `previous`, `source.json` 등)은 [installation.md](installation.md#저장소)에 있다.

```
~/.local/share/feature-skill/versions/<커밋>-<os>-<arch>/    # 읽기 전용
├── SKILL.md · scripts/ · prompts/ · schemas/ · references/ · agents/   # 소스의 .claude/skills/feature/ 와 같다
├── scripts/feature-live         # 실시간 로그 뷰어(--root 로 볼 작업 트리를 받는다)
├── hooks/                       # 관리형 훅 구현 넷(소스의 .claude/hooks/ 에서 온다). tool-output·precompact 는 scripts/hooks/ 에 있다
├── templates/
│   ├── entry/                   # 사용자 단위 진입 문서의 원본(/feature, /feature-patch)
│   ├── project/                 # init 이 프로젝트에 놓는 파일: config.sh, settings.json, hooks.json, 프로젝트 소유 훅, 위임 파일(delegator.sh), 호환 진입점(script-entry.sh)
│   ├── feature-patch/SKILL.md   # 이 버전의 /feature-patch 문서
│   ├── launcher.sh              # bin/feature-skill 의 원본
│   ├── shipped-files.tsv        # 이 커밋과 조상 커밋이 관리 경로에 배포한 적이 있는 파일의 해시 — 이관이 고친 파일을 가른다
│   └── feature-contract.toon · feature-patch.html
├── bin/                         # Rust 실행 파일 셋(feature-contract, feature-codex-app-server, feature-watch)과 runtime-manifest.json
└── release-manifest.json        # 모든 파일의 경로·SHA-256·권한

~/.claude/skills/feature/SKILL.md, ~/.claude/skills/feature-patch/SKILL.md   # 공용 진입 문서 — 결속된 버전을 고르고 그 버전의 문서를 읽게 한다

<project>/
├── .claude/feature/config.sh    # 프로젝트 설정
├── .claude/hooks/               # 위임 파일 넷 + 프로젝트 소유 훅(inject_conventions.sh, pre_bash_guard.sh)과 core_rules.md
├── .claude/skills/feature/scripts/hooks/   # 위임 파일 둘(tool-output.sh, precompact.sh) — 훅 등록 경로를 바꾸지 않으려고 이 자리에 둔다
├── .claude/agents/feature-<역할>-<내용 id>.md   # native Agent 정의
├── .claude/settings.json · .codex/   # 훅 등록과 Codex 가드
└── .agent-work/                 # 피처 상태(worktree 마다). runtime.json 이 런타임 버전의 결속이다
```

## 소스 저장소

```
.claude/
├── settings.json                # claude 훅 등록 — init 이 놓는 템플릿이기도 하다
├── hooks/
│   ├── core_rules.md            # 워커에게만 주입되는 필수 구현 규칙 (프로젝트에 맞게 수정)
│   ├── inject_conventions.sh    # UserPromptSubmit: 선택적 프로젝트 규범을 세션당 1회 주입 (파이프라인 child 는 제외)
│   ├── compact_recovery.sh      # SessionStart(compact): 컨텍스트 압축 직후 복구 — 세션에 결속된 피처가 있으면 그 projection(scripts/feature-recovery.sh), 없으면 SKILL.md·references·conventions 재확인 지침(경로만, 본문 미주입 — child 는 제외)
│   ├── pre_bash_guard.sh        # 지시 없는 커밋(ALLOW_COMMIT)·푸시(ALLOW_PUSH)·삭제(ALLOW_DELETE)·원복(ALLOW_RESTORE) 차단, 커밋·푸시 대상 저장소 결속, pgrep -f/pkill -f 차단
│   ├── feature_native_agent.sh  # native Agent 훅: dispatch 검증·프롬프트 주입, 실행 확인, SubagentHandback 형식 검사, 원문 결과 캡처
│   ├── feature_native_wake.sh   # PostToolUse(async): native 결과가 준비되면 메인 세션을 깨운다
│   └── feature_continuation_notice.sh # UserPromptSubmit·SessionStart: 전달되지 않은 자동 재개 결과를 알린다
└── skills/feature/
    ├── agents/                  # native Agent 정의 템플릿(역할별) — 모델·effort 를 채워 프로젝트의 .claude/agents/ 에 쓴다
    ├── templates/               # feature-contract.toon(계약 초안) · feature-patch.html(patch 페이지) · entry/(진입 문서) · project/(위임 파일·호환 진입점) · launcher.sh
    ├── SKILL.md                 # 진입 문서 — 필수 불변식·실행 명령·종료 상태 요약·"어느 참조 문서를 언제 읽는가" (압축 뒤에도 남도록 짧게 유지)
    ├── references/              # 상세 절차·계약 원문 — 해당 분기 직전에만 읽는다 (SKILL.md 가 시점을 지정, 러너가 [SKILL REFERENCE] 줄로 경로 안내 — 문서 작성 분기는 worktree conventions.md 경로도 같은 줄에)
    │   ├── phase0-design.md         # 최초 진입 / NEED_DOCS(DESIGN_MISSING): 사전 조건·worktree 초기화·request.txt·설계 초안(TOON) 작성
    │   ├── impl-docs.md             # NEED_DOCS(IMPL_DOCS_MISSING·CONTRACT_*): 구현 계약 초안(implementation·approach·units 절)
    │   ├── exit-states-resume.md    # NEED_USER 전 reason 과 런타임·이관 중단 코드의 행동·원장 link 답·재합의 우회 조건·체크포인트/지문 재개 규칙
    │   ├── done-finalize.md         # DONE 보고·finalize 승인/실행·커밋 경계
    │   ├── pipeline-contracts.md    # 구현 단위 직렬 실행·강제 규칙(역할 경계)·변경 소유권·세션/사용량 기록
    │   ├── pitfalls.md              # 함정 모음
    │   ├── native-agent.md          # exit 42 NATIVE_AGENT_REQUIRED: native Agent dispatch 절차·중단 코드
    │   └── codex-app-server.md      # Codex App Server backend: 호출 기록 상태·중단 코드(CODEX_TURN_* 등)·status/reconcile/discard 수리 절차
    ├── config.sh                # 프로젝트 설정의 템플릿(모델/effort/CLI·backend/라운드 한도/프로젝트 명령/경로/알림) — init 이 .claude/feature/config.sh 로 놓고, 그 뒤 어떤 명령도 고치지 않는다
    ├── bin/                     # Rust 런타임(git 무시 — 설치할 때 버전 디렉터리 안에, 스모크를 돌릴 때 여기에 만든다): feature-contract(계약 명령) · feature-codex-app-server(Codex App Server 런타임) · runtime-manifest.json(SHA-256·대상·ABI·codec 출처)
    ├── prompts/                 # 역할별 페르소나 템플릿 (envsubst 변수 치환 — unit 워커·unit 테스트 수정·빠른 검사 위반 수정 포함)
    ├── schemas/                 # 검증자/리뷰어/워커 판정 JSON 스키마 + implementation-units
    └── scripts/
        ├── feature-skill.sh     # 관리 명령 — update·init·rollback·status 와, 버전을 골라 실행하는 entry·run·exec·hook
        ├── feature-run.sh       # 러너 — 단계 연결·재개 지점·종료 코드 (--feature <id> 로 전용 worktree 확정)
        ├── run-entry.sh         # 인자 해석과 단독 명령, 피처 worktree 준비 — feature-run.sh 가 source
        ├── run-control.sh       # 러너 단일 실행 락·상태 기록·정지 출구·예기치 않은 종료 처리 — feature-run.sh 가 source
        ├── baseline-check.sh    # 기준선 기록의 신원·고지·귀속과 기준선 사전 검사 — feature-run.sh 가 source
        ├── run-gates.sh         # 계약 영향 미리 보기·중단된 세대 교체·G0·G1 과 진입 게이트 — feature-run.sh 가 source
        ├── reapprove.sh         # DONE 이후 승인 지문 확인과 재승인 — feature-run.sh 가 source
        ├── run-resume.sh        # 재개 지점 결정·사용자 수용 뒤 최종 검사·구현 리뷰 사용자 결정 — feature-run.sh 가 source
        ├── run-stages.sh        # 상태 기계(단계의 실행과 전이) — feature-run.sh 가 source
        ├── run-doc-gap.sh       # 대기 중인 gap의 수용, 워커 재개, 리뷰 재진입 전이
        ├── contract-impact.sh   # unit 계약 영향 확정·완료 체크포인트 현재성 게이트·--contract-impact 미리 보기 — feature-run.sh 가 source
        ├── contract-change.sh   # 실행 중 계약 변경 계획의 수용 전 판정
        ├── contract-change-txn.sh # 승인된 계약 변경의 적용 트랜잭션(적용·마무리·롤백·중단 복구) — contract-change.sh 가 source
        ├── check-fix-resume.sh  # 빠른 검사 수정 턴(check-fix) 재개 판정·수용 — feature-run.sh 가 source
        ├── unit-run.sh          # run_unit의 실행 순서와 재개 지점 연결
        ├── feature-worktree.sh  # 피처 전용 worktree 준비 및 기존 호출자의 공통 진입점
        ├── feature-patch.sh     # /feature-patch 페이지 빌드(finalize 전 worktree B→F 또는 finalize archive 의 feature.patch → .agent-work/feature-patch/<id>/) — 게시는 스킬이 한다
        ├── consensus-loop.sh    # 문서 합의 루프 — `design` | `impl` 인자 겸용, blocker 근거·Round 2 연계 검사
        ├── impl-review-loop.sh  # 구현 리뷰 라운드 전환과 종료 판정
        ├── fixer-acceptance.sh  # 수정자 결과의 수용 판정(disposition 검증·원장 반영, 불수용 표식) — impl-review-loop.sh 가 source
        ├── review-output.sh     # 리뷰어 출력 계약 검사·무효 출력(REVIEW_OUTPUT_INVALID) 기록 — impl-review-loop.sh 가 source
        ├── fast-check.sh        # 프로젝트 빠른 검사 연결(선택, FAST_CHECK_CMD) — worktree 루트 실행·타임아웃·결과 구분(통과/위반/실행 오류)·읽기 전용 확인·실행 기록. 같은 엔진으로 Unit 정적 검사(UNIT_CHECK_CMD)·위험도별 추가 검증(RISK_VERIFY_CMD)도 실행한다
        ├── check-plan.sh        # 검사 계획(check-plan.json) 사전 전달·오케스트레이터용 계약 작성 계획(contract-plan.json) — fast-check.sh 가 source
        ├── contract-evidence.sh # 계약 변경 영향 근거(contract-evidence.json) — 계약이 바꾸는 이름·문구를 적은 테스트·검사 파일 검색(참고 정보). fast-check.sh 가 source
        ├── contract-preflight.sh # 프로젝트 계약 preflight(선택, CONTRACT_PREFLIGHT_CMD) — 결과 해석·수용 직전 게이트. fast-check.sh 가 source
        ├── codex-app-server.sh  # Codex App Server backend 연결부(로더가 source) — 모델 0회 사전 검사·재전송 차단 게이트·호출 기록·세션 원장·사용량 행, 직접 실행하면 status/reconcile/discard/preflight
        ├── native-agent-bridge.sh # native Agent 요청 발행·결과 검증·수용, prepare-agents/redispatch/discard
        ├── native-agent-definitions.sh # native Agent 정의 파일의 렌더링·보장·등록 증거 판정 — native-agent-bridge.sh 가 source
        ├── native-continuation.sh # native 결과가 준비되면 같은 피처의 러너를 재개하는 감시자
        ├── native-wake-budget.sh # 깨우기 대기 예산 계산·감시 기록 판독·훅 등록(외부 timeout) 검사 — 감시자·깨우기 훅·init(필요 timeout) 이 source
        ├── native-envelope.sh   # dispatch 안내·자동 재개 envelope·러너 종료 결과 블록 렌더러
        ├── runner-watch.sh      # 러너 무진행 감시(알림만, 신호를 보내지 않는다)
        ├── notify-done.sh       # DONE 완료 ntfy 푸시 알림
        ├── parent-usage.sh      # 부모 오케스트레이터 사용량 수집·분석·비교 명령
        ├── cost-budget.sh       # native dispatch 직전의 비용 예산 재검사
        ├── feature-recovery.sh  # 압축 복구 projection(읽기 전용) — 세션에 결속된 진행 중 피처의 run-state·pending native 요청·이어가기·다음 허용 행동·참조 줄. compact_recovery.sh·hooks/precompact.sh 가 부른다
        ├── compact-policy.sh    # 조기 압축 설정 조회(status)·후보 검사(plan) — 읽기 전용, 설정을 쓰지 않는다
        ├── hooks/tool-output.sh # PostToolUse(Bash) 훅: feature-run.sh foreground 출력의 모델 표현만 결과 블록·필수 줄·검증된 원문 경로로 바꾼다(조건 불충족이면 원출력)
        ├── hooks/precompact.sh  # PreCompact 훅(설정 템플릿이 스킬 경로로 등록): 결속 피처의 상태 줄을 압축 요약에 남기라는 지침, 압축을 막지 않는다
        ├── post-run-report.sh   # DONE 뒤 사후 분석 보고서(post-run-report.json) — 비용·검증·실패 회고·규칙 개선 후보. 기존 기록 집계만(모델 호출 0회), 실패해도 DONE 유지
        ├── worker-invoke.sh     # run_worker(워커 1회 호출 + 사후 게이트) — feature-run.sh 가 source. tests/worker-regression.sh 가 같은 경로로 실제 워커를 부른다
        ├── worker-session.sh    # Feature Worker 세션 관리(세션 계약 지문·저널·handoff 회전) — worker-invoke.sh 가 source
        └── lib/                 # 런타임 모듈. 파이프라인의 진입점은 bootstrap.sh 하나(관리 명령은 로더를 쓰지 않는다)
            ├── bootstrap.sh     # 단일 로더 — 배치·경로 확정·필수 모듈 검사·config.sh 소유권 판정(source 전)·config.sh·버전 기본값·모듈·브리지/App Server 연결·설정 가드
            ├── paths.sh         # 배치(공용 버전·프로젝트 사본) 판정과 런타임·원본·실행 루트·설정 파일 경로(PROJECT_PATH_INVALID)
            ├── release.sh       # 버전 디렉터리의 id·조립·release-manifest.json 쓰기와 검증(RUNTIME_VERSION_INVALID)
            ├── binding.sh       # 피처의 버전 결속 .agent-work/runtime.json 의 생성·대조(RUNTIME_BINDING_*)
            ├── config-defaults.sh # 선택 설정의 버전 기본값과 필수 설정 이름(공용 배치)
            ├── manage/          # 관리 명령의 모듈 — scripts/feature-skill.sh 만 source 한다
            │   ├── store.sh     # 저장소의 잠금·스테이징·설치·기본 버전 전환·되돌리기·조회, 진입 문서
            │   ├── select.sh    # 피처·worktree·archive·프로젝트에서 실행할 버전 하나를 고른다
            │   ├── project.sh   # init 과 status 의 프로젝트 부분 — 파일·훅 등록·정의 검사
            │   ├── migrate.sh   # 종전 설치(프로젝트 사본)의 이관 — 보류 판정·분류·설정 비교·저널·되돌리기
            │   └── hook-route.sh # 훅 이벤트가 가리키는 피처의 버전을 고른다
            ├── config-layout.sh # config.sh 소유권 판정(feature_config_runtime_lines) — 로더와 이관이 같이 쓴다, 실행문 없음
            ├── runtime.sh       # 계약·포맷 버전 상수·JQ_PATH_DEFS·프롬프트/규칙 로더·tree 스냅샷·sha256/지문·JSON Schema 검사
            ├── runtime-artifact.sh # Rust 런타임 실행 파일의 경로(런타임 디렉터리 기준 절대 경로, PATH 조회 없음)·스테이징·manifest·검증(RUNTIME_ARTIFACT_INVALID) — 관리 명령·run-smokes 도 같이 쓴다
            ├── backend/
            │   ├── session.sh   # 세션 정책·claude 세션 인자/확정·codex 세션 어댑터·role_session_accept(레거시 codex 원장 확정은 legacy/codex-cli.sh 로 위임)
            │   ├── router.sh    # 역할 → CLI/backend 라우팅·run_readonly_json_role/run_edit_role(backend 별 구현으로 위임만)
            │   └── legacy/      # 명시했을 때만 쓰는 레거시 backend(기본값은 native·app_server) — 로더가 항상 source 한다
            │       ├── claude-cli.sh # claude_cli backend(CLAUDE_BACKEND=legacy_cli) — claude -p 실행 본문·워커 CLI 도구 제한
            │       └── codex-cli.sh  # codex_cli backend(CODEX_BACKEND=legacy_exec) — codex exec/exec resume 실행 본문·원장 확정
            ├── worktree/        # archive(반영 기록) · merge(병합 후보) · verify(격리 검사) · apply(중단 복구 포함 반영) · finalize(순서)
            ├── review/          # checkpoint(재개) · resolution(사용자 결정 연결) · gates(진입 검사) · reviewer(읽기 전용 턴) · fixer(수정 턴)
            ├── worker/          # context(구현 문맥) · prompt(렌더링) · delivery(전달 기록) · changes(쓰기 범위) · result(결과 판정) · accept(수용)
            ├── unit/            # check(정적 검사) · reverify(확정 재검증) · resume(결과 재사용) · verify(검사와 재시도) · complete(완료 기록)
            ├── contract/
            │   ├── change/      # checkpoint(기존 근거 보호) · hold(후보 보관) · restore(보관본 복원)
            │   ├── scope.sh     # feature-scope manifest·기준선 가드·CLI 종료 코드≠의미적 완료·결과/경로/범위 가드
            │   ├── unit.sh      # 구현 단위 manifest·unit 유효 계약 스냅샷·rolling implementation context
            │   ├── consensus.sh # 문서 합의 체크포인트 공용 정의
            │   ├── chain-recovery.sh # 비파괴 사슬 복구의 호환 진입점 — chain-recovery/ 아래 책임별 모듈을 로드
            │   ├── chain-recovery/   # 근거·계획·세대·질문·시도·계보·검사·조회·취소: 읽을 파일은 이 디렉터리의 README.md 참고
            │   ├── feature-contract.sh # 계약 명령(bin/feature-contract)의 bash 래퍼
            │   └── review.sh    # 범위·승인·수정자 재개 지문·리뷰 계약 문서 지문·fix_ref·impl_approval_current·verify_approved_fingerprint
            ├── state/
            │   ├── escalation.sh # 합의 단계 사용자 에스컬레이션 수리 체크포인트·consensus_stage_accepted
            │   ├── review-resolution.sh # 구현 리뷰 교착의 사용자 결정 — 검증·원장·새 attempt 승계·손상 판정
            │   ├── doc-gap.sh   # 구현 후 DOC_GAP 재개 체크포인트
            │   ├── doc-gap/
            │   │   ├── record.sh                 # 질문과 근거의 체크포인트 생성
            │   │   ├── paths.sh                  # gap을 일으킨 경로 식별
            │   │   ├── diagnosis.sh              # 완료 unit의 영향 판정
            │   │   ├── review.sh                 # 리뷰 gap 워커 결과의 재사용 근거
            │   │   ├── evidence.sh · evidence.jq # 승인된 원문 인용 검증
            │   │   ├── worker.sh                 # unit별 해결 근거 전달과 반복 질문 판정
            │   │   └── scope-extension.sh        # 범위 확장 요청의 검증·적용·승계
            │   ├── decision-record.sh # 답 검증과 append-only 원장 기록
            │   └── decision/
            │       ├── event.sh   # 대기 이벤트 지문과 입력 템플릿
            │       ├── submit.sh  # 기록 전용·적용 명령 분기
            │       ├── prepare.sh # 원장·초안·확장 요청 후보의 사전 검증
            │       ├── scope.sh   # 부분 기록을 포함한 범위 확장 승인 대조
            │       ├── targets.jq # 답별 대상 레코드 선택
            │       ├── constraints.jq # 대상에 연결된 기존 규칙 조회
            │       ├── claims.jq  # 명시적 문장·선택지·시간 한도 비교
            │       ├── draft.jq   # 답 묶음 전체의 충돌 판정
            │       ├── render.jq  # 검사를 통과한 답의 계약 후보 생성
            │       └── apply.sh   # 검증된 입력을 일반 수용 게이트에 게시
            ├── handoff.sh       # 부모 세션 인계 모듈 진입점
            ├── handoff/
            │   ├── binding.sh    # 인계 기록의 현재성 확인. 읽기 전용 훅은 이 모듈만 사용
            │   ├── questions.sh  # 미답 목록과 편집 가능한 입력 사본
            │   ├── action.sh     # 종료 사유별 행동·실행 조건·명령 선택
            │   ├── progress.sh   # 중단의 전제와 재실행 입력 비교
            │   ├── references.sh # 참조 문서 범위와 계약 작성 자료
            │   └── result.sh     # 종료 결과 발행. 출력 표현은 native-envelope.sh 담당
            ├── cost-budget.sh   # 비용 예산 판정(새 유료 호출 직전)
            ├── parent-usage.sh  # 부모 오케스트레이터 요청별 사용량의 관측·귀속·보고
            └── telemetry.sh     # usage.jsonl 기록·요금표·비용 추정·usage_summary

.claude/skills/feature-patch/SKILL.md  # /feature-patch — 피처 변경분을 비공개 페이지로 올린다

install.sh                       # 첫 설치 — 소스 저장소 기록 → feature-skill update → (프로젝트를 주면) init

rust/                            # Rust 런타임 소스(feature-skill update 가 빌드)
└── crates/                      # feature-contract · feature-codex-app-server · feature-runtime-core
    ├── feature-watch-core/      # Feature Watch 관찰 로직(등록부, worktree 찾기, 상태·시간·진행률, 비용, 로그 꼬리, 알림 대상). GUI 의존성 없음
    │   └── src/state/           # ledger(원장) · wait(대기) · applied(원본 반영) · native(요청) · process(생존 확인) · units(진행률)
    └── feature-watch/           # 세 번째 런타임 실행 파일 — feature-skill watch --json, 러너·init 의 자동 등록

apps/feature-watch/              # Feature Watch 메뉴 막대 앱(Tauri 2, 자체 Cargo 작업 공간 — 설치·스모크는 빌드하지 않는다)
├── src-tauri/                   # 앱 크레이트: 트레이, 팝오버 창, 우클릭 메뉴, 새로 고침 스레드, 알림, 명령, 폰 페이지를 보내는 읽기 전용 서버(src/mobile/), 설정·권한 파일과 아이콘
├── ui/                          # 팝오버 화면과 폰 페이지(mobile/). 둘이 shared.js 와 style.css 를 함께 쓴다(HTML·CSS·JS, 프레임워크 없음)
└── scripts/                     # check.sh(검사와 .app 빌드) · install.sh(~/Applications 설치)

tests/                           # 무과금 스모크(smoke-*.sh)와 픽스처(shared-layout-fixture.sh, embedded-install.sh), 유료 회귀(*-regression.sh)와 고정 사례(*-cases/)

.codex/
├── hooks.json                   # codex PreToolUse 훅 등록 (프로젝트 레벨)
└── hooks/worker_guard.sh        # 워커 가드: commit/push·index 조작·삭제·프로젝트 밖 이동 차단, 검사 못 한 호출은 불허 (프로젝트별 보호를 추가하면 지문을 CODEX_APP_GUARD_REVIEWED_SHA256 에 등록)

feature-live                     # 실시간 로그 뷰어 (러너가 자동으로 연다 — tail -f 대체, 수동 실행은 feature-skill exec feature-live --root <작업 트리>)
conventions.md                   # 선택: 모든 역할에 추가 주입할 프로젝트 규범
```

프롬프트(페르소나)·판정 스키마·흐름 제어가 분리되어 있어 문구 수정은 `prompts/*.md`,
판정 필드 변경은 `schemas/*.json`, 루프 정책은 `scripts/*.sh`만 건드리면 된다.
