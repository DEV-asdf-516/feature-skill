---
name: feature
description: 복잡한 피처를 다중 에이전트 합의 파이프라인으로 처리한다. 오케스트레이터가 사용자 요구 원문(request.txt)과 구조화 피처 계약 초안(TOON — 설계 절, 이어서 구현·방식·unit 절)을 쓰고, 러너(feature-run.sh)가 초안을 정본으로 수용해 검증자 합의 → 워커 구현 → 리뷰 수렴 → 최종 테스트를 기계적으로 연결하며, 사용자 판단이 필요한 지점에서만 오케스트레이터로 돌아온다. 사용자가 "feature" 또는 "피처"를 명시하며 기능 구현을 요청할 때 사용한다. 사소한 수정·단일 파일 변경에는 사용하지 않는다.
---

# feature

오케스트레이터는 계약 초안·사용자 질문·보고를 맡는다. 설계 합의 → 구현 합의 → unit 직렬 실행 → 리뷰 → 최종 검사는 러너가 제어한다. 역할을 대신 수행하지 않는다.

## 시작과 재개

`<skill_dir>`은 공용 진입점 `feature-skill entry`가 선택한 읽기 전용 디렉터리 또는 이 프로젝트 사본이다. 원본 Git 루트에서 한 줄만 실행한다. 셸 명령·heredoc·필터와 묶거나 `feature-live`를 직접 실행하지 않는다.

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id>
```

- 최초·재개 모두 같다. 러너가 정한 피처 worktree 의 `.agent-work/`만 사용한다. `--new`는 앞선 기록을 archive하고 같은 피처를 처음부터 시작할 때만 쓴다.
- 설정은 공용 `.claude/feature/config.sh` 또는 사본의 `config.sh`다. 모델·effort, TEST_CMD·LINT_CMD, CLI 로그인·훅 등 설치 문제는 `references/phase0-design.md`의 사전 조건을 확인한다.
- **압축·재개 뒤 복구** 시 공용 진입부터 다시 하고 현재 단계 자료를 디스크에서 다시 읽는다. 자동 재개가 소유한 실행을 중복 시작하지 않는다. 경로·단계를 모르면 러너 출력과 `run-state.json`을 확인한다.
- **판정은 종료 코드와 reason으로만 한다.** 러너가 출력한 `[SKILL REFERENCE]`를 따라 행동하기 전에 그 파일을 Read 로 읽고 해당 절차를 적용한다. 줄 범위가 있으면 **그 offset·limit만** 읽고, 해당하는 추가 절만 열어 본다. 없으면 아래의 해당 파일 전체를 읽는다. 파일이 없거나 읽히지 않으면 진행하지 않는다. 누락 경로와 복구 명령을 보고한다.
- 독립적인 Read와 검색을 한 응답에 묶는다. 러너 결과와 이미 받은 알림에 있는 정보를 따로 조회하지 않는다. 경고나 불일치가 있을 때만 원문 로그의 해당 구간을 확인한다.

## 정상 진행

1. **exit 3 NEED_DOCS**. `DESIGN_MISSING`은 `references/phase0-design.md`에 따라 사용자 원문 request.txt와 설계 초안을 만든다. `IMPL_DOCS_MISSING`은 `references/impl-docs.md`와 `references/phase0-design.md`를 따른다. 같은 명령에 `--contract-draft`를 붙여 받은 초안에 구현·방식·unit을 더한다. 초안 준비 뒤 원래 명령을 다시 실행한다.
2. **exit 42 NATIVE_AGENT_REQUIRED**. 경고 없는 PREPARED 또는 유효한 NEXT_NATIVE 알림의 지시대로 Agent 또는 SendMessage에 dispatch 한 줄을 정확히 한 번 그대로 넘긴다. 다른 모델·격리·재전송·결과 요약 전달 금지. 정상 자동 재개 중에는 알림을 기다린다. 폴링·수동 재실행 금지. 별도 대기 명령, 수동 모드, 오류·거부·경고, 다른 state, `NATIVE_*` 또는 `SESSION_CLI_MISMATCH`는 `references/native-agent.md`를 따른다. Agent 발화로 통과를 판정하지 않는다.
3. **exit 0 DONE**. `references/done-finalize.md`에 따라 변경·검증·비용을 보고하고 사용자에게 원본 반영을 묻는다. **finalize·커밋·푸시·유료 실모델 회귀는 각각 명시적 승인이 필요하다.** 승인 시에만 원본에서 같은 명령에 `--finalize`를 붙인다. 반영 결과·커밋 요청과 미승인 수용 `USER_ACCEPTED_UNAPPROVED`도 그 문서를 따른다. 미승인 수용을 DONE으로 보고하지 않는다.

## 계약 경계

- 초안을 쓰거나 수정할 때마다 직전에 worktree `conventions.md`가 있으면 **Read로 처음부터 끝까지 직접 읽고** 각 material decision과 인용 코드에 대조한다. 같은 줄의 `[CONTRACT PLAN]`과 근거 안내도 확인한다.
- request.txt는 최초 기록 뒤 불변이다. 계약 자연어는 Concise English, 원문·질문·답·인용은 원문 그대로다. `contract-draft.toon`만 편집한다. 러너가 검사·수용하는 `feature-contract.json`, projection, `contract-state.json`, 합의·리뷰·완료 기록, lock·지문·세션·가드는 손대지 않는다. `--contract-impact`로 변경 영향을 미리 본다.
- **원장 `decisions.jsonl` 은 append 만 한다.** 전제가 같은 답은 재사용한다. 새 제품 판단·권한만 묻는다. 합의 blocker·gap의 실제 답은 출력된 입력을 채워 `--record-decision`으로 기록한다. 러너 질문 밖의 새 USER_DECISION만 직접 추가한다. 외부 동작·설계 변경은 design과 `request.amendments`, 구현 수단만 바뀌면 impl이다. DISPOSITION은 러너만 쓴다.
- USER_RESOLVED는 사용자 해결이다. 기존 BLOCK과 이후 게이트를 보존한다. DOC_GAP은 답한 DEC와 resolved_gap_refs만 동기화하며 재합의를 요구하지 않는다. 워커 진입 뒤 계약 변경은 계획 원문을 보여 사용자 승인을 받은 뒤에만 적용한다.
- 파일 삭제(CHANGE_DELETE_DENIED), 무단 원복, 임의 체크포인트 복구·승인·세션 초기화 금지. 범위 밖 변경·불확실한 결과는 보존한다. 승인 뒤 코드가 달라지면 재리뷰 없이 완료하지 않는다. 승인 없이 .claude/ALLOW_* 플래그를 만들지 않는다.

## 예외 처리

- exit 3 `CONTRACT_DRAFT_INVALID`, `CONTRACT_INVALID`, `DECISION_JOURNAL_INVALID`는 위 구현 문서에 따라 초안·자신의 새 원장 줄만 진단대로 고친다. `DECISION_INPUT_INVALID`는 원장을 보존하고 입력만 고친다.
- exit 2 NEED_USER 또는 exit 1 ENV_ERROR는 `references/exit-states-resume.md`에서 reason을 제목에 포함하는 절 전체를 읽는다. 답 기록·초안 수정·재실행 전에도 해당한다. 통합 절은 `DEADLOCK`/`MAX_ROUNDS`, `TEST_RETRIES_EXHAUSTED`/`APPROVAL_STALE_REPEATED`다.
- `ASK_USER`·합의 교착은 모든 blocker를, `UNDECIDED`·`REVIEW_DOC_GAP`은 미결정을 그대로 전달한다. REVIEW_ESCALATION은 원장 대신 이슈별 사용자 결정과 `--review-resolution`을 사용한다.
- `CONTRACT_TAMPERED`, `DECISION_JOURNAL_TAMPERED`, `REQUEST_SOURCE_CHANGED`, `LEGACY_FEATURE_CONTRACT`, `DESIGNER_CANDIDATE_REJECTED`, `CONTRACT_PREFLIGHT_ERROR`, `UNIT_TEST_COMMAND_INVALID` 및 그 밖의 중단은 detail을 보고하고 사용자 결정을 기다린다. `PROJECT_PATH_INVALID`, `RUNTIME_*`(`RUNTIME_ARTIFACT_INVALID` 포함), `MIGRATION_*`은 해소 전에 진행하지 않는다.
- `WORKER_SESSION_*`은 추가로 `references/pipeline-contracts.md`의 worker stage 절도 읽는다. 역할·원장·범위·계약 버전·비용의 세부 규칙은 같은 문서, `CODEX_TURN_*`·`CODEX_APP_SERVER_*`는 `references/codex-app-server.md`, 함정은 `references/pitfalls.md`에 있다.
- 세션 요약 요청 시 `<저장소>/.claude/skills/feature/specs/feature_<번호>/session/SESSION-<YYYY-MM-DD>-<피처>.md`에 결정·미해결 쟁점·다음 단계를 적는다.
