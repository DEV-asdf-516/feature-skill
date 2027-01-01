# Phase 2 — DONE 보고 · finalize · 커밋 경계


## 제품 수동 인수는 별도

`DONE`과 리뷰 APPROVED는 제품의 수동 검수 완료가 아니다. MANUAL AC가 있으면 finalize에 정확한 후보의 관측 증거 또는 명시적 사용자 보류 receipt(`--product-acceptance <JSON>`)가 필요하다. 보류는 `DEFERRED`로 남기며 합격으로 보고하지 않는다. 형식과 상태 의미는 [product-acceptance.md](product-acceptance.md)를 따른다. 기존 `user_acceptance`는 리뷰 미승인 예외 수용이며 이 제품 인수와 다른 값이다.

> feature 스킬 참조 문서(`SKILL.md` 에서 분리한 원문). 읽는 시점: 러너가 exit 0(`DONE`) 으로 돌아온 직후, `--finalize` 를 실행하기 직전과 그 결과(exit 0/1/2)를 처리할 때, 사용자가 커밋을 요청했을 때.

## 승인 후 정상 반영

- DONE은 리뷰 승인·최종 검사 통과·승인 지문 일치를 뜻한다. 러너가 제공한 완료 요약을 먼저 사용한다. 없으면 아래 Phase 2의 jq 조회로 post-run-report.json을 읽는다. 비용의 보고/추정/미관측과 하한, 수정 턴·리뷰 라운드, 단위·전체 검사, 실패 분석과 개선 후보를 구분한다. 요약에 없는 결정과 위임 사항은 해당 기록에서만 확인한다. 보고서 누락·손상 또는 미결정·계약 위반·반복 수정 이력이 있으면 아래 Phase 2 절에서 해당 진단을 확인한다. 후보를 자동 반영하지 않는다.
- 변경과 주요 결정, 수동 삭제 등 미수행 사항을 보고한다. 사용자에게 원본 반영 승인을 받는다. 명시적인 승인이 없으면 원본을 건드리지 않는다. 승인 시 원본에서 `bash <skill_dir>/scripts/feature-run.sh --feature <id> --finalize`를 한 번 실행한다. 병합 결과 검사가 필요하면 러너가 수행한다. 충돌·미검증·정리 실패·지문 변경 등 정상 반영 외의 결과는 아래 Phase 2의 해당 분기를 읽고 사용자에게 돌린다. 임의 해결·검사 생략·자동 재실행은 금지한다.
- FINALIZED는 원본 working tree에만 반영한 상태다. archive 경로와 결과를 알리고 `/feature-patch <id>`로 패치 페이지를 만들 수 있다고 안내한다. 커밋·푸시는 각각 별도 승인과 아래 강제 규칙을 따른다. 미승인 수용·반영 진단·재승인도 해당 전용 절을 먼저 읽는다.

## Phase 2 — 보고 + finalize 질문 (오케스트레이터)

피처 worktree 에서 보고에 쓰는 필드를 한 번에 읽는다. 같은 응답에서 원장·선택 기록도 필요한 필드만 조회한다. 전체 전사나 호출별 전달 내역은 집계가 불완전하거나 원인 확인이 필요한 항목만 추가로 읽는다. 명령이 실패하면 원본 보고서의 상태와 필수 필드를 직접 확인한다.

```bash
jq -ce -f <skill_dir>/scripts/lib/done-summary.jq .agent-work/post-run-report.json
```


`DONE`이면 변경 요약·라운드 수(`run-state.json.history`, `usage.jsonl`)·원장 `decisions.jsonl` 의 주요 사용자 결정·`delegated_choices`를 한 번에 보고한다. 러너가 DONE 직후 만든 `.agent-work/post-run-report.json`(모델 호출 없이 기존 기록을 집계한 사후 분석 — 형식은 `references/pipeline-contracts.md` 의 "DONE 뒤 사후 분석 보고서")을 읽어 함께 보고한다: 관측 비용(보고 비용과 추정 비용을 구분하고, `cost_unknown_invocations` 는 0 달러가 아니라 미관측으로 말한다.
`totals_are_lower_bound` 가 true 면 usage 기록 일부를 읽지 못한 것이므로 합계를 "최소 이만큼"으로 말한다)·수정 턴과 리뷰어 재호출 횟수·unit/feature 단계별 검증 결과·`failure_analysis`·`rule_candidates`. `candidate_cause` 는 후보일 뿐이고 `root_cause` 가 `UNKNOWN` 이면 원인을 단정해 말하지 않으며, 절감액은 계산돼 있지 않다(unknown). `rule_candidates` 는 **제시만 한다** — DONE 뒤 코드·conventions·검사 규칙을 스스로 고치지 않고, 사용자가 고른 개선만 별도 작업으로 한다(이 worktree 의 승인된 코드는 건드리지 않는다). 보고서가 없으면(생성 실패 경고) 같은 명령으로 재실행하면 모델 호출 없이 다시 만들어진다. 실행 중 워커 `DOC_GAP`, 리뷰어 `CONTRACT_VIOLATION`/`UNDECIDED_APPROACH`, 반복된 수정자 수정이 있었으면 그 지점의 계약 implementation·approach 절이 material decision 을 충분히 정했는지(어떤 material 선택이
워커에게 남았는지, 반대로 local expression 을 불필요하게 REQUIRED 로 적었는지)를 함께 분석해 보고한다 — 모델 이름별 문서 길이 조정·capability score·profile 은 만들지 않는다. `DONE` 은 리뷰 승인 + 전체 `TEST_CMD`/`LINT_CMD` 통과 + 승인 지문 유효를 뜻하며 여기서 상태 기계는 끝난다
— 러너는 worktree 를 지우거나 원본에 반영하지 않는다.

**아직 수행하지 않은 파일 삭제.** 사용자가 직접 지우기로 한 파일(그 결정을 참조하는 `MANUAL` AC — `references/impl-docs.md` 의 "파일 삭제가 필요할 때")이 있으면 경로·정한 시점·확인 방법을 "아직 수행하지 않음"으로 따로 보고한다. `DONE` 은 그 삭제를 포함하지 않는다. 사용자가 했다고 확인하기 전에는 완료로 말하지 않고, 대신 지우지 않는다. 시점이 finalize 뒤면 finalize 결과를 보고할 때 다시 알리고 실행할 명령을 준다.

보고 뒤 **사용자에게 finalize 여부를 묻는다**(자동 실행 금지):

> 작업이 완료되었습니다. 피처 worktree 결과를 원래 작업공간에 커밋 없이 반영하고 worktree 를 정리할까요?

- **승인** → `--finalize` 를 실행한다. 러너는 기존 worktree 만 찾고(없으면 만들지 않음) 검증(같은 저장소·브랜치 일치·러너 없음·`DONE`·승인 지문·기준선 B 존재·dirty submodule 없음) → archive → 원본에 무커밋 3-way 반영 → worktree/피처 브랜치 정리 순으로 진행하고, 결과를 보고한다. 종료 코드 0 = `FINALIZED`(또는 already finalized), 2 = `FINALIZE_CONFLICT` / `FINALIZE_MERGE_FAILED` / `FINALIZE_MERGE_UNVERIFIED` / `APPLY_INCOMPLETE` / `APPLIED_CLEANUP_INCOMPLETE`(사용자 확인 필요), 1 = 거부·오류(원본·worktree 불변).
  ```bash
  bash <skill_dir>/scripts/feature-run.sh --feature <id> --finalize     # 원본 working tree 에서 실행 (수동 --worktree/--branch 를 썼다면 같은 인자)
  ```
  반영 모델은 `HEAD` 대비 diff 가 아니다. worktree 생성 시 원본의 dirty 상태까지 snapshot 했으므로 `B` = 생성 당시 tree(`feature.json.bootstrap_tree`), `F` = 지금 worktree tree, `O` = 지금 원본 tree 로 두고 **`merge(B, O, F)`** 를 `git merge-tree --write-tree --merge-base=B O F` 로 object 상에서만 계산한다
  — B 에 있던 원본 dirty 변경은 중복 적용되지 않고, 피처 실행 중 원본에서 생긴 변경(O)은 보존되며, 같은 파일의 떨어진 hunk 는 자동 병합된다. 결과는 원본에 **working tree 변경으로만** 들어간다: commit·stash·branch 변경·checkout·reset 없음, 실제 index 는 읽지도 쓰지도 않으므로 staged 상태가 byte 그대로 남는다(임시 index 로 `read-tree O` → `read-tree -m -u O R`).
  적용 뒤 원본을 다시 snapshot 해 계산해 둔 merge tree 와 같은지 검증하고, 그 뒤에만 `git worktree remove` + `git branch -D`(정확히 피처 브랜치이고 다른 worktree 가 쓰지 않을 때) 를 한다. 결과 상태: 원래 브랜치 + 피처 코드가 working tree 에 반영 + 커밋 없음 + worktree/브랜치 제거.
  **여기서 피처 작업은 끝이다.** 커밋은 사용자가 따로 요청할 때만(강제 규칙).
  finalize 결과 보고 끝에 "`/feature-patch <id>` 로 이 피처의 patch 페이지를 만들 수 있다" 한 줄을 덧붙인다. 스스로 실행하지 않는다.
  - archive: 반영·삭제보다 먼저 `<원본>/.agent-work/archive/worktree/<id>/<timestamp>/` 에 `manifest.json`(feature.json + B/O/F/merge tree), `feature.patch`(B→F, `--binary`), `finalize.json`(status·trees·`source_after_tree`·cleanup·충돌 목록), `agent-work/`(worktree 의 `.agent-work` 사본)를 남긴다. archive 실패 = finalize 중단(아무것도 바꾸지 않음).
    공용 런타임의 피처면 `manifest.json` 과 `finalize.json` 의 `runtime` 에 결속(`.agent-work/runtime.json` 과 같은 객체)도 남는다. worktree 를 정리한 뒤의 `--finalize` 재실행·`--finalize-diagnose`·`/feature-patch` 는 그 버전으로 읽는다. 결속이 없는 archive 는 프로젝트 사본이 만든 것이라 기본 버전으로 읽고 `[INFO]` 로 알린다.
    archive 의 결속 기록끼리 다르면 `RUNTIME_BINDING_INVALID` 다(`references/exit-states-resume.md`).
  - `FINALIZE_CONFLICT`(exit 2): B/O/F 가 같은 부분을 바꿨다. 자동 해결·모델 위임 없음. 원본 내용·index·worktree·브랜치·archive 전부 그대로이고 충돌 경로는 로그와 `finalize.json.conflict_files` 에 있다. 사용자가 원본 쪽을 정리하거나 worktree 쪽을 고친 뒤(worktree 를 고쳤으면 사용자 승인 뒤 `feature-run.sh --feature <id> --reapprove` 로 재승인·verify — 아래 "DONE 이후 재승인") 같은 명령으로 재시도한다.
  - **병합 결과 M 검사.** M 이 검사한 F 와 다르면(피처 진행 중 원본에 생긴 다른 미커밋 변경과 합쳐짐) 텍스트 충돌이 없어도 합친 코드는 아무도 검사하지 않은 코드다. 러너는 archive·반영 전에 M 을 원본 저장소의 임시 detached worktree(TMPDIR)에 풀고, 피처 worktree 의 gitignore 대상(의존성 등, 최상위 항목) 중 M 에서도 ignored 인 것만 symlink 로 걸고(프로젝트 사본에 든 스킬 런타임의 빌드 산출물 `bin/`·`.runtime-gen-*` 와 스킬 소스 저장소의 `rust/target` 은 걸지 않는다 — 검사가 바꾸면 피처 worktree 의 것이 바뀐다. `.claude/` 처럼 상위 디렉터리째 ignored 면 그 경로만 항목별로 나눠 건다), 사본이 링크 밖에서 M 과 같은지 확인한 뒤(다르면 `INCONCLUSIVE`, cause `check_tree_mismatch` · 비교 자체가 실패하면 cause `check_tree_compare_failed`) 정상 verify 와 같은 명령·한도(`RISK_VERIFY_CMD` → `TEST_CMD`+`LINT_CMD`, `VERIFY_TIMEOUT_SEC`)로 모델 없이 검사한다. 원본·실제 index·피처 worktree 의 추적 파일은 쓰지 않는다. 결과는 `finalize.json.merge_verification`(B/O/F/M·명령·결과·로그 `.agent-work/merge-verify/*.log`·symlink 한 의존성)에 남는다. M = O(같은 delta 가 이미 원본에 있음)면 `NO_SOURCE_CHANGE`, M = F 면 `SAME_AS_VERIFIED_TREE` 이고 검사하지 않는다.
    - `FINALIZE_MERGE_FAILED`(exit 2): M 이 검사에 실패했다. F 는 통과했으므로 원본의 다른 변경과 합쳐서 생긴 실패일 수 있다. 아무것도 쓰지 않는다(archive 없음). 우회 옵션은 없다. 실패 로그와 원본 쪽 미커밋 변경을 사용자에게 보이고, 사용자가 상호작용을 정리한 뒤(worktree 를 고쳤으면 `--reapprove`) 같은 명령으로 재시도한다.
    - `FINALIZE_MERGE_UNVERIFIED`(exit 2): M 을 검사하지 못했다(INCONCLUSIVE·TIMEOUT·exit 126/127, 위험도 판정 불가, 검사가 사본을 바꿈). 아무것도 쓰지 않는다. 환경 원인을 해소해 재시도하거나, 사용자가 검사 없이 그 M 을 반영하기로 정하면 안내된 해시 그대로 `--finalize --accept-merge <M>` 으로 넘긴다. 그때도 검사는 다시 돌고, 실패(FAIL)면 여전히 막힌다. 반영되면 `merge_verification.user_accepted_unverified=true` 가 남는다. 원본이 그 사이 바뀌면 해시가 달라져 다시 거부된다.
  - **반영 원장과 중단 복구.** `finalize.json.status` 는 `PENDING`(archive) → `APPLYING`(원본 쓰기 직전) → `APPLIED` → `FINALIZED` 순이다. `APPLYING`·`APPLY_INCOMPLETE` 기록이 남은 채 다시 실행하면, 피처 tree 가 기록과 같은지 확인한 뒤 지금 원본을 기록의 O(`source_before_tree`)·R(`merge_tree`)과 경로 단위로 대조한다.
    - 원본 = R 이면 반영은 끝난 것이다. 재적용·새 archive 없이 같은 기록을 잇고 정리한다.
    - 원본 = O 면 반영되지 않았다. 그 기록을 `ABANDONED` 로 닫고 새로 진행한다.
    - O→R 경로가 모두 O 또는 R 내용이고 그 밖이 그대로면 일부만 들어간 것이다. 남은 경로만 반영한다.
    - 그 밖이면(어느 쪽도 아닌 내용, 반영 대상 밖 변경) `APPLY_INCOMPLETE`(exit 2)로 멈춘다. 경로별 분류(`finalize.json.recovery`: applied/pending/other)를 사용자에게 보이고, 원본을 되돌리지 않는다. 사용자가 그 경로를 O 나 R 내용으로 정리하면 같은 명령이 이어서 반영한다.
    - materialize 가 도중에 실패하거나 적용 결과가 R 이 아니어도 `APPLY_INCOMPLETE` 다. materialize 가 원본을 바꾸지 않고 거부되면 `FAILED`(exit 1)이고, 재실행은 처음부터다.
  - `APPLIED_CLEANUP_INCOMPLETE`(exit 2): 원본 반영과 검증은 끝났는데 worktree 제거나 브랜치 삭제가 실패했다. 반영은 되돌리지 않는다. 사유(`finalize.json.cleanup.error`)를 사용자에게 보고하고, 해소 뒤 같은 명령을 다시 실행하면 정리만 재시도한다(delta 재적용 없음).
  - 재실행 안전: 같은 lifecycle 의 `FINALIZED` 기록이 있으면 `already finalized` 로 끝나고(worktree 재생성·delta 재적용 없음), finalize 이후 원본이 바뀌었으면 `FINALIZE_STALE` 로 알린다. `bootstrap_tree` 가 없는 오래된 worktree(version 1 의 `new-from-branch`)는 기준선을 추측하지 않고 거부한다 — 그 결과는 사람이 옮긴다.
- **거부·보류** → worktree·피처 브랜치·원본 모두 그대로 두고 종료한다. 사용자에게 worktree 경로와 브랜치만 다시 알려 준다.

## 사용자 수용 (`USER_ACCEPTED_UNAPPROVED`) 과 미승인 반영 (`--apply-unapproved`)

`USER_ACCEPTED_UNAPPROVED`(exit 0)는 DONE 이 아니다. 구현 리뷰 에스컬레이션에 사용자가 `ACCEPT_CURRENT` 로 답했고(`references/exit-states-resume.md` 의 `REVIEW_ESCALATION` 절), 러너가 모델 없이 최종 검사(`RISK_VERIFY_CMD` → `TEST_CMD`+`LINT_CMD`)를 통과시켰다는 뜻이다. 리뷰 승인·승인 지문은 없다.
보고는 사실을 나눠서 한다: "검사 통과 / 리뷰 미승인 / 사용자 예외 수용 / 원본 미반영". `.agent-work/user-acceptance.json` 의 `unresolved_issues`(미해결 issue 전체)·`verification`(실행한 검사와 결과, unit 검사·targeted test 는 `NOT_RERUN`)을 그대로 전한다. DONE·FINALIZED·"승인됨"이라고 말하지 않는다.
사후 보고서(`.agent-work/post-run-report.json`, `status: USER_ACCEPTED_UNAPPROVED`)의 `outcome` 이 같은 사실을 나눠 담는다(`references/pipeline-contracts.md` "DONE 뒤 사후 분석 보고서"). 옵션 없는 재실행은 모델·검사 0회로 같은 상태를 보고한다. `--review-resolution`·`--reapprove`·`--new-review-attempt`·`--finalize` 는 거부된다(상태 불변). 처음부터 다시 하려면 `--new` 다.

원본 반영은 사용자가 따로 지시할 때만 한다. 정상 finalize 와 같은 엔진(B/O/F 3-way·임시 index·archive·적용 뒤 tree 검증)을 미승인 모드로 쓴다.

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id> --apply-unapproved --plan                 # 읽기 전용 계획(원본·index·worktree·archive 불변. 반영 도중 끊긴 기록이 있으면 복구 상태와 남은 경로만 보인다)
bash <skill_dir>/scripts/feature-run.sh --feature <id> --apply-unapproved                        # 병합 결과 = 검사한 피처 tree 일 때 반영
bash <skill_dir>/scripts/feature-run.sh --feature <id> --apply-unapproved --accept-merge <tree>   # 병합 결과가 다를 때, 계획이 보인 그 tree 를 검사 없이 반영하기로 사용자가 정한 경우만
```

- 먼저 `--plan` 결과(원본 HEAD, B/O/F, 병합 결과 R, 바뀔 경로, R 이 검사한 F 와 같은지)를 사용자에게 보인다. 수용 기록이 지금 worktree·계약과 맞지 않으면 계획부터 거부된다(새 수용이 필요하다).
- `APPLY_MERGE_UNVERIFIED`(exit 2): R 이 F 와 다르다 — 원본의 다른 변경과 합친 코드는 검사하지 않았다. 아무것도 쓰지 않는다. 사용자가 그 R 을 검사 없이 반영하기로 정하면 계획이 보인 해시 그대로 `--accept-merge` 로 넘긴다. 원본이 그 사이 바뀌면 해시가 달라져 다시 거부된다.
- `APPLY_CONFLICT`(exit 2): B/O/F 충돌. 자동 해결하지 않고 아무것도 쓰지 않는다(archive 없음). 원본 쪽을 사용자가 정리한 뒤 다시 `--plan` 하거나, 충돌 경로마다 어느 쪽 내용을 쓸지 사용자가 정한다.
  그 결정은 `--resolve-conflict <경로>=feature|source`(경로마다 한 번, 충돌 경로 전부)로 넘긴다. 러너가 그 결과 tree 를 만들어 계획에 해시로 보인다. 결과는 검사하지 않은 tree 이므로 반영은 같은 `--resolve-conflict` 에 `--accept-merge <그 해시>` 를 더해야 한다.
  포괄적인 ours/theirs 는 없다. 충돌 아닌 경로·누락·중복 지정은 거부된다. 결정은 `finalize.json.acceptance.conflict_resolutions` 에 남는다.
- 반영 성공(exit 0)은 `finalize.json` 의 `status` 가 `APPLIED_UNAPPROVED`, `approval` 이 `USER_ACCEPTED_UNAPPROVED` 이고 `acceptance` 에 결정 해시·미해결 issue·`merge_verification`(`SAME_AS_VERIFIED_TREE` / `NOT_RUN_USER_ACCEPTED_MERGE`)이 남는다. 커밋·stash·index 변경 없음. **worktree·브랜치·archive 는 보존한다**(정상 finalize 와 달리 정리하지 않는다 — 정리는 사용자가 따로 정한다).
- 재실행: 같은 lifecycle 의 `APPLIED_UNAPPROVED` 기록이 있으면 `already applied` 로 끝나고 delta 를 다시 적용하지 않는다. 그 뒤의 정상 `--finalize` 도 거부된다. 이후 정상 승인을 얻으려면 사용자가 따로 정한 절차로 한다.
- 커밋은 정상 경로와 같이 사용자 지시가 있을 때만 한다. `feature_finalized_source_current` 는 `APPLIED_UNAPPROVED` 기록도 대조하되 "리뷰 승인 없는 사용자 수용"이라고 알린다.

## 기존 반영의 읽기 전용 진단 (`--finalize-diagnose`)

쓰는 때: 이미 반영된(정상 finalize·미승인 반영·러너 밖 수동 반영) 피처가 지금 원본에 어떤 상태로 남아 있는지 확인해야 할 때다. 수동 archive(`finalize.json` 없이 `manifest.json` 만 있는 `<timestamp>-manual` 등)도 읽는다.

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id> --finalize-diagnose [--archive-dir <archive 디렉터리>]   # 기본은 가장 최근 archive
```

- 피처 delta(B→F)의 경로마다 지금 원본이 F 내용(있음)·B 내용(없음)·그 밖(달라짐 — 반영 뒤 수정·다른 세션·충돌 해결)인지, 기록된 반영 결과(merge tree) 이후 피처 delta 밖에서 바뀐 경로(다른 세션·후속 작업 — 피처 소유가 아님)를 나눠 보인다.
- 판정: `APPLIED_INTACT`(원본 = 반영 결과) / `FEATURE_DELTA_PRESENT`(피처 delta 는 모두 있고 그 밖이 바뀜) / `NOT_APPLIED` / `UNDETERMINED`(섞임 — 사람이 확인).
- 아무것도 쓰지 않는다: 원본 working tree·실제 index·worktree·archive 불변, 같은 delta 재적용 없음, 자동 원복 없음. archive 나 과거 F 의 검사 결과를 지금 원본의 검사 기록으로 옮기지 않는다 — 지금 원본의 검증은 따로 돌린다.

## DONE 이후 재승인 (`--reapprove`)

쓰는 때: `DONE` 뒤 피처 worktree 의 범위(feature-scope) 안 코드를 고쳐 승인 지문이 바뀌었고, 그래서 `--finalize` 가 `승인 지문이 유효하지 않음` 으로 거부할 때다.
재승인은 기존 리뷰 루프와 verify 를 다시 거치게 하는 명령이다. 리뷰어 호출은 유료이므로 **사용자 승인 뒤에만** 실행한다(오케스트레이터가 스스로 부르지 않는다).

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id> --reapprove    # 원본 working tree 에서 실행 (finalize 거부 문구가 이 명령을 그대로 보여 준다)
```

- **옵션 없는 DONE 재실행의 경고.** 옵션 없이 다시 실행하면 종전처럼 아무것도 다시 돌리지 않고 exit 0 이다(run-state 불변). 그때 승인 지문이 현재 worktree 와 다르면 `[WARN]` 한 줄이 이 명령을 안내한다.
  지문을 확인할 수 없으면(`approved.fingerprint` 없음·계산 실패) 그 사실을 `[WARN]` 으로 알린다. `--feature` 없이 돈 피처는 재승인할 수 없다고 안내한다.
- **사전 판정(모델·검사 명령 0회).** 순서는 ① 같은 lifecycle 의 finalize 기록 중 반영된 것(`APPLIED`·`APPLIED_CLEANUP_INCOMPLETE`·`FINALIZED`) ② 이전 승인 지문 존재와 현재 지문 계산 ③ 범위 밖 변경 경고 ④ 지문 유효 확인 ⑤ 합의·구현 입력이다.
  ④ 에서 지문이 이미 유효하면 `[reapprove] 승인 지문 유효` 를 출력하고 exit 0 으로 끝난다(재승인 기록 없음).
  ⑤ 는 design 합의·impl 합의(또는 사용자 수리)·DOC_GAP 대기 없음·`worker-result.json` DONE·unit 완료 체크포인트·기준선/워커 결과 가드가 모두 DONE 당시와 같아야 한다. 재승인은 범위 안 코드 변경만 다룬다 — 합의 문서·unit 계약을 바꿨으면 거부된다.
- **거부.** `[FAIL] 재승인 거부 — <사유>. <다음 행동>` 과 `[SKILL REFERENCE]` 한 줄 뒤 exit 1 이다. run-state(status DONE·history·`updated_at`)·`usage-summary.json`·체크포인트·작업 트리·재승인 기록은 바뀌지 않는다.
  worktree 가 없으면(finalize 로 정리됐거나 시작하지 않은 피처) 새 worktree·브랜치를 만들지 않고 거부한다. 같은 lifecycle 기록이 `CONFLICT`·`FAILED`·`PENDING` 이면 거부하지 않는다 — 충돌을 worktree 에서 고친 뒤 재승인할 수 있다.
  `--new`·`--finalize`·`--contract-impact`·`--new-review-attempt` 와 함께 쓰거나 `--feature` 없이 쓰면 아무것도 만들지 않고 거부한다.
  사전 판정 앞의 기존 중단점(계약·원장 무결성 `CONTRACT_TAMPERED`·`DECISION_JOURNAL_*`·`REQUEST_SOURCE_CHANGED`, 혼합 설치 `ENV_ERROR`)에 걸려도 종료 코드는 그 중단점의 것이지만 run-state·`usage-summary.json` 은 바뀌지 않는다.
  DONE 피처의 재실행(옵션 없음·`--reapprove`, `--new` 제외)은 상태 기록을 멈춰 두고, `--reapprove` 만 아래 전이에서 푼다. 원인을 고친 뒤 같은 명령을 다시 실행한다.
- **범위 밖 변경 경고.** 승인 당시 tree(`review-impl.json` 의 APPROVE `tree`) 대비 feature-scope 밖 경로가 바뀌었으면 경로마다 `[WARN]` 을 내고 진행한다(사용자 결정 — 거부가 아니다).
  그 변경은 리뷰·승인 지문 대상이 아니며 finalize 때 원본에 함께 반영된다. 사용자에게 그 경로를 알리고, 반영을 원하지 않으면 finalize 전에 직접 정리하게 한다. 승인 tree 를 알 수 없으면 목록을 만들지 못했다는 `[WARN]` 만 낸다.
- **전이.** 판정을 통과하면 `.agent-work/reapprovals.jsonl` 에 한 줄(이전·현재 지문, 승인·현재 tree, 범위 안 변경 파일, 범위 밖 변경, patch 경로)을 붙이고, 승인 tree 가 있으면 `reviews/reapprove-<시각>.patch`(승인 이후 범위 안 변경)를 남긴다.
  그 뒤 run-state 를 `review RUNNING` 으로 바꾸고 기존 리뷰 루프로 간다. 기록 저장이나 이 전이가 실패하면 exit 1 이고 run-state 는 DONE 그대로다. 이 기록 뒤 중단되면 옵션 없이 다시 실행해도 review 부터 이어진다(run-state 가 이미 DONE 이 아니다).
- **리뷰는 새 attempt Round 1 전체 리뷰다.** 리뷰 루프의 기존 규칙(낡은 APPROVE → 새 attempt)이 그대로 적용된다. 입력은 기준선 대비 현재 범위 전체 diff 이고, patch 는 사람이 보는 기록일 뿐 리뷰어 입력이 아니다.
  REQUEST_CHANGES → 수정자, 빠른 검사 위반 → check-fix 워커, verify 실패 → verify-fix 워커, `MAX_IMPL_ROUNDS` 는 기존 규칙 그대로다. unit 구현(worker stage)·합의는 다시 돌지 않는다.
- **`STALE_COUNT`·`APPROVAL_STALE_REPEATED` 와의 구분.** 그 카운터는 한 파이프라인 실행 안에서 승인 뒤 verify 진입 전·테스트 뒤 지문이 다시 어긋나는 것을 센다.
  재승인은 사용자의 DONE 뒤 변경을 진입에서 감지해 verify 를 거치지 않고 review 로 보내므로 이 카운터를 올리지 않는다(DONE 시점의 `stale_count` 는 0).
- **누적 한도는 초기화하지 않는다.** `test_retries`·`fast_check_retries` 는 피처 누적 그대로이고 재승인 전용 완화 규칙은 없다.
- **알림·보고.** 완료 알림은 피처당 1회라 재승인 DONE 에서는 다시 보내지 않는다(`이미 발송됨` 로그만). 사후 분석 보고서는 재승인 기록이 늘어 다시 만들어지고(재사용 조건이 승인 지문과 `reapprovals.jsonl` 지문 둘 다다 — 수정자가 코드를 첫 승인 상태로 되돌려 승인 지문이 같아져도 다시 만든다), `reapprovals` 에 재승인 기록 행이 그대로 실린다.
  재승인의 리뷰어·수정자 호출은 `usage.jsonl` 에 쌓여 피처 전체 비용에 들어간다. 재승인 DONE 뒤에는 위 Phase 2 대로 보고하고 finalize 여부를 다시 묻는다.

## 커밋·finalize 강제 규칙 (어길 수 없음)

- 워커·리뷰어·수정자는 커밋·푸시 금지. 커밋은 사용자가 요청했을 때만 — **finalize 와 commit 은 별개다.** 두 상태를 구분한다: ① worktree 가 아직 있는 `DONE` — 오케스트레이터가 그 worktree 에서 `verify_approved_fingerprint`(`scripts/lib/contract/review.sh`)로 승인 지문을 재확인한 뒤 `touch .claude/ALLOW_COMMIT`(1회용 플래그) 후 `fixer` 세션에 별도 호출로 위임(러너 인계용 native 수정자가 아니라 오케스트레이터가 따로 띄우는 CLI 호출 — `pitfalls.md` 1절).
  푸시는 커밋 승인에 포함되지 않는다 — 사용자가 푸시를 따로 지시했을 때만 `touch .claude/ALLOW_PUSH` 를 만든다. 두 플래그 모두 이 프로젝트 저장소(같은 저장소의 피처 worktree 포함)의 커밋·푸시에만 쓰이고, 다른 저장소가 대상이면 가드가 막으니 사용자에게 그 저장소에서 직접 실행할 명령을 준다.
  ② `FINALIZED`(worktree 는 없고 결과가 원본 working tree 에 있음) — 승인 지문은 worktree 와 함께 사라졌으므로 대신 원본에서 `feature_finalized_source_current <id>`(feature-worktree.sh; archive `finalize.json.source_after_tree` 와 지금 원본 tree 대조)가 성공해야만 커밋을 허용한다.
  finalize 이후 사용자가 원본을 고쳤으면(`FINALIZE_STALE`) 승인된 상태 그대로가 아니므로 그 변경을 사용자에게 확인시킨 뒤 결정한다. 어느 경우든 커밋은 원본 working tree 에서, 사용자 지시 뒤에만.
  ```bash
  bash -c 'source <skill_dir>/scripts/lib/bootstrap.sh; source <skill_dir>/scripts/feature-worktree.sh; feature_finalized_source_current <id>'
  ```
- **finalize 는 사용자 승인 없이는 실행하지 않는다.** `DONE` 뒤 오케스트레이터가 반드시 묻고, 승인 답이 있을 때만 `--feature <id> --finalize` 를 실행한다. 러너·훅·다른 에이전트가 자동으로 부르지 않는다.
- **finalize 의 불변식.** 3-way(B/O/F) 충돌은 자동 해결하지 않는다(모델 위임 금지, `FINALIZE_CONFLICT` 로 반환). 검사한 F 와 다른 병합 결과 M 은 격리 사본에서 검사를 통과하거나 검사 불가 M 을 사용자가 `--accept-merge` 로 정했을 때만 반영한다. 원본 index 는 읽지도 쓰지도 않는다(임시 index 만). 원본에 commit·stash·checkout·reset 을 하지 않는다. archive 가 만들어지기 전에는 어떤 파괴적 정리도 하지 않고, finalize 가 실패하면 worktree·브랜치를 삭제하지 않는다. 적용 결과가 기대 merge tree 와 다르면 실패로 보고만 하고 자동 원복하지 않는다(사용자 변경을 추측해 지우지 않는다 — archive 의 patch/tree 로 사람이 복구).
- 마지막 APPROVE 이후 코드가 조금이라도 바뀌면 재리뷰 없이 종료 금지 — 러너의 verify 단계가 지문으로 강제한다.
