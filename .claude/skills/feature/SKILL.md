---
name: feature
description: 복잡한 피처를 다중 에이전트 합의 파이프라인으로 처리한다. 오케스트레이터가 사용자 요구 원문(request.txt)과 구조화 피처 계약 초안(TOON — 설계 절, 이어서 구현·방식·unit 절)을 쓰고, 러너(feature-run.sh)가 초안을 정본으로 수용해 검증자 합의 → 워커 구현 → 리뷰 수렴 → 최종 테스트를 기계적으로 연결하며, 사용자 판단이 필요한 지점에서만 오케스트레이터로 돌아온다. 사용자가 "feature" 또는 "피처"를 명시하며 기능 구현을 요청할 때 사용한다. 사소한 수정·단일 파일 변경에는 사용하지 않는다.
---

# feature

피처 하나를 설계 합의부터 최종 테스트까지 처리한다. 오케스트레이터(이 세션)는 **계약 초안 작성과 사용자 질문만** 하고, 나머지 제어는 `scripts/feature-run.sh` 가 맡아 판단이 필요할 때 돌아온다.

세션 요약을 요청받으면 `<저장소>/.claude/skills/feature/specs/feature_<번호>/session/SESSION-<YYYY-MM-DD>-<피처>.md`에 쓴다(결정·미해결 쟁점·다음 단계).

`<skill_dir>` = 이 SKILL.md 가 있는 디렉터리 — 공용 진입 문서가 준 `skill_dir=`(피처가 결속된 버전, 읽기 전용) 또는 프로젝트 사본.

## 참조 문서 — 해당 분기 직전에 반드시 읽는다

상세 절차와 계약 원문은 `<skill_dir>/references/` 에 있다. 아래 시점마다 **행동하기 전에 그 파일을 Read 로 읽고**(그 행의 파일 전부), 이 요약만으로 계약 작성·사용자 질문·결정 기록·재실행·finalize 를 하지 않는다.

| 시점 | 읽을 파일 |
|---|---|
| 피처 최초 진입 · `NEED_DOCS(DESIGN_MISSING)` · request.txt·설계 초안 작성·수정 전 | `references/phase0-design.md` + worktree `conventions.md`(있는 경우) |
| `NEED_DOCS`(`IMPL_DOCS_MISSING`·`CONTRACT_*`·`DECISION_JOURNAL_INVALID`) · 구현 계약 초안 작성·수정 전 | `references/impl-docs.md` + `references/phase0-design.md`(3번 conventions 대조·4번 material decision 확인·지목된 선례 확인) + worktree `conventions.md`(있는 경우) |
| exit 2 `NEED_USER`(모든 reason) · exit 1 · 사용자 답을 기록하거나 초안을 고쳐 재실행하기 전 | `references/exit-states-resume.md` — 제목에 그 reason 이 든 절(`### … <reason> …`) 전체. 두 reason 이 한 절을 쓰기도 한다(`DEADLOCK`/`MAX_ROUNDS`, `TEST_RETRIES_EXHAUSTED`/`APPROVAL_STALE_REPEATED`). `WORKER_SESSION_*` 는 그 절에 더해 `references/pipeline-contracts.md` 의 worker stage 절도 읽는다 |
| exit 0 `DONE` · `--finalize` 실행 전과 결과 처리 · 커밋 요청 | `references/done-finalize.md` |
| `NATIVE_RESULT_REJECTED` · `NATIVE_*`/`SESSION_CLI_MISMATCH` 중단 · exit 42 진단·경고·승인 | `references/native-agent.md` |
| 로그에 `CODEX_TURN_*`·`CODEX_APP_SERVER_*` | `references/codex-app-server.md` |
| worker 단계(unit·워커 세션), 역할 경계, 원장·결정 scope, 범위·projection·소유권, 계약 버전, 비용 보고, `WORKER_SESSION_*` | `references/pipeline-contracts.md` |

- 러너는 멈출 때 `[SKILL REFERENCE]` 줄로 읽을 파일의 경로(절이 정해지면 줄 범위도)를 준다 — 범위가 있으면 그 절 전체가 표의 파일 대신이다. 같은 줄의 `[CONVENTIONS]`(worktree `conventions.md`)와 `[CONTRACT PLAN]`(실제 검사·정책 경로·역할 권한) 경로도 초안을 쓰기 전에 읽는다. 출력을 줄여 읽었으면 이 줄을 찾아 읽는다.
- 함정 모음: `references/pitfalls.md`
- **파일이 없거나 읽히지 않으면 진행하지 않는다.** 기억이나 이 요약으로 대신하지 않고, 누락 경로와 출력된 복구 명령을 사용자에게 보고한다.
- **압축·재개 뒤 복구.** 컨텍스트가 압축됐거나 세션을 재개했으면 공용 `/feature` 는 진입 문서의 `feature-skill entry` 부터 다시 하고, 현재 단계의 참조 문서를 디스크에서 다시 읽는다. 단계나 worktree 를 모르면 같은 명령으로 러너를 재실행해 종료 상태와 `피처 worktree:` 줄로 확인한다(`run-state.json` 은 힌트).

## 필수 불변식 (어길 수 없음 — 원문은 참조 문서)

- **계약을 쓰거나 고치기 전에 conventions 를 직접 읽고 대조한다.** 초안의 design·implementation·approach 절을 쓰거나 고칠 때마다(DOC_GAP·에스컬레이션 답 동기화 포함) 그 직전에 피처 worktree 의 `conventions.md` 를 **Read 도구로 처음부터 끝까지** 읽는다. 파일이 없으면(러너도 `[CONVENTIONS]` 를 붙이지 않는다) 이 의무는 없다. 기억으로 대신하지 않는다. material decision(DEC)과 근거(evidence)로 인용하는 코드마다 대조한다 — 다르면 규칙이 우선이다(원문: `references/phase0-design.md` 3번·4번 B).
- **계약은 초안 수용으로만 바뀐다.** 정본 `feature-contract.json` 을 직접 고치지 않는다 — `.agent-work/contract-draft.toon` 을 쓰거나(정본이 있으면 `--contract-draft` 로 받는다) 고친 뒤 재실행하면 러너가 검사·수용한다. 계약 자연어 값은 Concise English, 사용자 원문·결정 질문/답·코드 인용은 원문 그대로다. `request.txt` 는 최초 1회 뒤 불변이다. `feature-scope.json`·`implementation-units.json` 은 러너의 projection 이라 쓰지 않는다.
- **새 판단만 묻는다.** 기존 계약·원장·이벤트를 먼저 조회한다. 같은 전제의 답은 재사용하고, 미결 질문은 이벤트에 연결해 한 번만 전달한다. 제품 의미나 새 권한이 갈릴 때만 묻고 임의의 ‘영향 없음’은 금지한다.
- **사용자 결정 원장 `decisions.jsonl` 은 append 만 한다.** 러너가 물은 질문(합의 blocker·gap)의 답은 출력된 입력에 사용자의 실제 답만 채워 `--record-decision` 으로 기록한다 — 원장 줄을 손으로 만들지 않는다. 러너에 질문이 없는 새 결정만 USER_DECISION 한 줄을 직접 append 한다(scope = 처음 영향을 주는 단계: 요구·외부 동작·설계 → `design`, 구현 수단만 → `impl`). 기존 줄 수정·삭제 금지(DISPOSITION 은 러너만 쓴다). 요구가 바뀌면 gap 답으로 우회하지 않고 scope=design 결정 + 초안의 `request.amendments` 로 한다. 구현 리뷰 교착(`REVIEW_ESCALATION`)의 답은 원장에 쓰지 않는다(`--review-resolution`).
- **`USER_RESOLVED` 는 검증자 PASS 가 아니다.** 사용자 결정으로 단계를 넘어가도 리뷰 JSON 의 BLOCK 과 review/verify/DONE 게이트는 그대로다.
- **`DOC_GAP` 은 사용자 결정으로 종결된다.** 답을 approach DEC 에 최소한으로 동기화하고(`resolved_gap_refs` 에 gap key), 검증자·디자이너 재승인을 요청하지 않으며, gap 과 무관한 레코드를 고치지 않는다.
- **워커가 진입한 뒤의 계약 변경은 계획 승인 뒤에만 적용한다.** 초안·원장 끝의 새 결정은 러너가 수용 전에 계획으로 멈춘다(`CONTRACT_CHANGE_*`). 계획을 그대로 보이고 승인받은 뒤에만 그 ID 를 `.claude/ALLOW_CONTRACT_CHANGE` 에 쓰고 `--runner-approval --contract-change-apply` 를 실행한다(`exit-states-resume.md`). 메모는 `.agent-work/notes.md` 에 적는다.
- **체크포인트·지문을 손으로 고치지 않는다.** `contract-state.json`·`consensus-*.json`·`review-impl.json`·`doc-gap-resume.json`·`*-escalation-resume*.json`·`review-resolutions.jsonl`·`*.lock.json`·`worker-baseline.tree`·`worker-session.json`·세션·가드 파일을 수정·재계산·삭제해 진행시키지 않는다. 참조 문서가 허용한 조작만, 사용자 확인 뒤에.
- **자동 원복 금지(변경 소유권).** 범위 밖 변경·불확실한 워커 결과·기준선/projection 변조는 보존하고 사용자에게 보고한다. `git restore`/`checkout --`/`reset --hard` 로 되돌리지 않는다. 어떤 역할도 파일을 삭제하지 못한다 — 계약에도 넣지 않고(`CHANGE_DELETE_DENIED`) 누가 언제 지울지 사용자가 정한다(`references/impl-docs.md`).
- **자동 승인·임의 복구 금지.** 판정은 스키마 검증된 JSON(PASS/BLOCK, APPROVE/REQUEST_CHANGES, DONE/UNDECIDED)만 신뢰한다. "대충 통과 간주"·같은 프롬프트 재전송·세션 초기화·fresh 세션 강제를 하지 않는다. 마지막 APPROVE 뒤 코드가 바뀌면 재리뷰 없이 끝내지 않는다.
- **커밋·푸시·finalize 는 각각 사용자의 명시적 지시가 있을 때만.** `DONE` 은 커밋도 원본 반영도 아니다. finalize 는 물어서 승인받은 뒤에만. 워커·리뷰어·수정자는 커밋·푸시 금지.
- **native Agent 의 보고는 판정이 아니다.** 러너가 준 dispatch 한 줄을 그대로 넘길 뿐이다 — 프롬프트·결과를 옮겨 적거나 요약하지 않고, 모델·Agent 를 바꾸지 않으며, 실패한 요청을 대신 수행하지 않는다(`references/native-agent.md`).
- **유료 실모델 회귀는 사용자 승인 없이 실행하지 않는다.** `.claude/ALLOW_*` 플래그를 지시 없이 만들지 않는다.

## 실행

사전 조건: 프로젝트 설정 `config.sh`(공용: `.claude/feature/`, 사본: `<skill_dir>/`)의 역할별 모델·effort·`TEST_CMD`·`LINT_CMD`, `claude`·`codex`·`jq`·`uuidgen`·`envsubst` 설치·로그인, 훅 등록, 저장소 루트에서 실행(상세: `references/phase0-design.md`).

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id> # 처음·재실행 공통
bash <skill_dir>/scripts/feature-run.sh --feature <id> --new # 같은 worktree 에서 처음부터(이전 산출물은 archive)
bash <skill_dir>/scripts/feature-run.sh --feature <id> --contract-draft # 정본을 TOON 초안(+ .base)으로 받기
bash <skill_dir>/scripts/feature-run.sh --feature <id> --record-decision <f> # 대기 중인 질문의 답 기록
bash <skill_dir>/scripts/feature-run.sh --feature <id> --new-review-attempt # REVIEW_OUTPUT_INVALID·REVIEW_ESCALATION 뒤 승인 시
bash <skill_dir>/scripts/feature-run.sh --feature <id> --finalize # DONE 뒤, 승인 시에만(원본에서)
bash <skill_dir>/scripts/feature-run.sh --feature <id> --contract-impact # 읽기 전용(모델·검사 0회): 초안 오류, 다시 도는 합의·unit, 변경·복구 계획
feature-skill rebind --feature <id> [--apply] # 멈춘 피처의 버전 이동(원본, 승인 시에만)
```

- **worktree 기준.** 러너가 `--feature <id>` 로 전용 worktree(`<저장소 옆>/<repo>-feature-<id>`, branch `feature/<id>`)를 정한다. request.txt·초안·원장과 `.agent-work/` 는 전부 **그 worktree 안에서만** 다룬다.
- 흐름: `preflight → design 합의 → impl 합의 → worker(unit 직렬) → review → verify → done`. 재실행은 항상 같은 명령이고 재개 지점은 러너가 고른다.
- 러너를 다른 명령·heredoc 과 한 줄로 묶지 않고, `feature-live` 를 직접 실행하지 않는다. 정체 진단이 필요하면 `runner-watch.sh <worktree>` 를 함께 띄운다(STALL 은 실패 확정 아님). 중단은 사용자 결정 뒤 러너와 자손 전체를 TERM, 같은 명령으로 재실행.

## 종료 상태별 다음 행동 (요약 — 행동 전 위 표의 파일을 읽는다)

**종료 코드와 reason 으로만 다음 행동을 정한다.**

| exit | status / reason | 다음 행동 |
|---|---|---|
| 0 | `DONE` | 결과 보고(`.agent-work/post-run-report.json` 의 비용·검증·실패 분석·개선 후보 — 제시만) → finalize 여부를 **질문** |
| 3 | `NEED_DOCS` `DESIGN_MISSING` | request.txt + 설계 초안 작성 → 재실행(첫 실행은 항상 이 상태) |
| 3 | `NEED_DOCS` `IMPL_DOCS_MISSING` | `--contract-draft` 초안에 구현 계약 작성 → 재실행 |
| 3 | `NEED_DOCS` `CONTRACT_DRAFT_INVALID`/`CONTRACT_INVALID`/`DECISION_JOURNAL_INVALID` | 진단대로 초안·자기 새 원장 줄을 고침 → 재실행 |
| 3 | `NEED_DOCS` `DECISION_INPUT_INVALID` | 원장 불변. `--record-decision` 입력을 고쳐 같은 명령 |
| 2 | `NEED_USER` `ASK_USER`/`DEADLOCK`/`MAX_ROUNDS`(합의) | 모든 blocker 를 그대로 전달 → `--record-decision` → 초안 반영 → 재실행 |
| 2 | `NEED_USER` `REVIEW_ESCALATION` | 이슈마다 FIX/DISPUTE/CONTRACT_CHANGE/STOP/ACCEPT_CURRENT 질문 → 템플릿 → `--review-resolution <파일>` |
| 2 | `NEED_USER` `UNDECIDED`/`REVIEW_DOC_GAP` | 미결정을 그대로 전달 → `--record-decision` + approach DEC 최소 동기화 → 재실행 |
| 2 | `NEED_USER` `CONTRACT_TAMPERED`/`DECISION_JOURNAL_TAMPERED`/`REQUEST_SOURCE_CHANGED`/`LEGACY_FEATURE_CONTRACT`/`DESIGNER_CANDIDATE_REJECTED`/`CONTRACT_PREFLIGHT_ERROR`/`UNIT_TEST_COMMAND_INVALID` | 보고 후 사용자 결정. 자동 복구·원복 없음 |
| 2 | `NEED_USER` `UNIT_CHECKPOINT_CHAIN_STALE` | `--contract-impact --json` 의 복구·`replan`·`release` ID 승인 → 안내된 `.claude/ALLOW_*` 에 기록 → 재실행 |
| 2 | `NEED_USER` 그 밖(`DOC_GAP_*`·`SCOPE_*`·`UNIT*`·`WORKER_*`·`REVIEW_OUTPUT_INVALID`·`*_CHECK_*`·`RISK_VERIFY_*` 등) | detail 을 보고하고 멈춘다. 처리는 사용자가 정한다 |
| 42 | `NATIVE_AGENT_REQUIRED` | 출력된 PREPARED dispatch 나 `NEXT_NATIVE` envelope 한 줄을 `Agent`/`SendMessage` 에 **한 번** 넘긴다. 다른 state 는 `references/native-agent.md` |
| 1 | `ENV_ERROR`(`RUNTIME_ARTIFACT_INVALID` 포함) · `PROJECT_PATH_INVALID` · `RUNTIME_*` · `MIGRATION_*` | 진행 금지. 그 절대로 해소한 뒤 재실행. 다른 버전으로 대신하지 않는다 |
| 0 | `USER_ACCEPTED_UNAPPROVED` | DONE 아님(리뷰 미승인 수용). `references/done-finalize.md` |
| `--finalize` 0/2/1 | `FINALIZED` / `FINALIZE_*`·`APPLY*_INCOMPLETE` / 거부 | 결과 보고. 자동 해결 없이 사용자에게(`references/done-finalize.md`) |
