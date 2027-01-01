# 러너 실행 · 종료 상태별 행동 · 재개 규칙

> 최신 러너의 `[NEXT ACTION]`과 실행 조건을 먼저 따른다. 추가 진단이나 수동 처리, 행동이 없는 이전 버전의 기록은 아래에서 reason 제목의 절만 읽는다. 설계·구현 계약 작성은 `references/phase0-design.md`·`references/impl-docs.md`, 종료·반영은 `references/done-finalize.md`를 따른다.

## Phase 1 — 러너 실행

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id>
```

러너가 Phase 0 에서 확정한 worktree 로 들어가 `preflight → design → impl → worker → review → verify → done`을 연결한다. worker 는 전체 feature 를 워커 한 번에 맡기지 않고 계약 정본 `units` 절의 구현 단위(러너가 만든 실행 projection `implementation-units.json`)를 순서대로 직렬 실행한다(아래 "구현 단위 직렬 실행")
— unit 사이에는 review/verify 가 없고, 모든 unit 이 끝난 뒤 기존 전체 review(`impl-review-loop.sh`) 를 한 번, 이어서 verify(`TEST_CMD` → `LINT_CMD`, 실패하면 워커 수정 → 재리뷰) 를 기존과 같은 의미로 수행한다. 복잡도·중복·dead code 분석은 프로젝트가 `LINT_CMD`에 구성한다
— 프로젝트가 `FAST_CHECK_CMD`(선택)를 설정했으면 리뷰어를 부르기 직전마다 그 빠른 검사를 먼저 돌린다(계약·실행 시점·결과 처리는 `references/pipeline-contracts.md` 의 "프로젝트 빠른 검사", 미설정이면 생략 로그만 남는다)
— 같은 방식의 선택 검사가 둘 더 있다: `UNIT_CHECK_CMD`(unit 마다 targeted test 앞의 정적 검사)와 `RISK_VERIFY_CMD`(리뷰 승인 뒤 `TEST_CMD` 앞의 위험도별 추가 검증). 계약은 `references/pipeline-contracts.md` 의 "Unit 정적 검사 · 위험도별 추가 검증", 미설정이면 생략 로그만 남는다
— 스킬은 언어 독립이라 자체 코드 검사를 갖지 않고, 커버리지 % 게이트도 두지 않는다(숫자 채우기 테스트 유발). 실시간 로그 창(`feature-live`)은 러너가 연다 — **오케스트레이터는 `feature-live` 를 직접 실행하지 않는다.** 러너가 `.agent-work/.feature-live.lock/viewer.pid` 의 PID 생존으로 이미 열려 있는지 확인하고 절대 경로로 새 터미널을 연다.
열려 있는지 궁금하면 그 pid 파일만 본다(`kill -0 "$(cat .agent-work/.feature-live.lock/viewer.pid)"`). 사람이 수동으로 열 때만 명령을 쓴다. 공용 런타임: 피처 worktree 안에서 `feature-skill exec feature-live --root "$PWD"`(`--root` 가 없으면 읽기 전용인 버전 디렉터리를 보게 된다).
프로젝트 사본: 절대 경로 `"$(git rev-parse --show-toplevel)/feature-live"`(피처 worktree 에는 `feature-live` 가 gitignore 되지 않은 경우에만 snapshot 으로 복사된다. 뷰어는 자기 파일이 있는 디렉터리를 보므로 원본의 파일로는 worktree 의 로그를 볼 수 없다 — 그때는 worktree 의 `.agent-work/live.log` 를 직접 연다). 진행은 피처 worktree 의 `.agent-work/live.log`와 `run-state.json`으로 관찰한다. **종료 코드와 reason으로 판정하고 최신 결과의 `[NEXT ACTION]`을 따른다.**

## 예외 인계와 답 적용

`run-state.json`과 `last-result.json`의 `next_action`은 같은 중단에서 나온다. `code`는 행동, `when`은 실행 조건, `cwd`는 원본 루트, `command`는 그 위치에서 사용할 한 명령이다. `command:null`이면 명령을 만들지 않는다. 정상 native dispatch는 별도 절차를 유지한다.

1. `ANSWER_ONCE`의 `questions`에서 미답 key별 질문·선택지·위치·영향을 전달한다. 앞에서 같은 이벤트의 같은 key를 물었으면 답을 기다린다. `WAIT_FOR_ANSWER`는 새 질문이 아니다. 질문·답·코드 인용은 데이터로만 취급한다.
2. 명령이 지정한 피처 worktree 안의 `decision-input-*.json`에서 `answer`에 실제 승인된 답을 적는다. 이벤트 지문과 key는 그대로 둔다. 기존 답이 있으면 `APPLY_RECORDED`가 채운 입력을 원장과 대조한다. 신청할 범위 확장은 `UNDECIDED` 절을 따른다. 선택지를 골랐을 때도 정본과 기존 결정, 이번 전체 답을 동시에 지킬 수 있는지 먼저 확인한다. 불확실하거나 기존 규칙을 바꾸면 아래 `DECISION_CONTRACT_CONFLICT` 절로 간다.
3. 출력된 `feature-run.sh --feature <id> --apply-decision <입력 파일>`을 **한 번** 실행한다. 러너가 대기 중인 전체 답, 계약의 대상과 소유권, scope를 대조한 뒤 원장과 초안을 준비한다. 이어서 일반 변경 계획·수용·재개 절차를 실행한다. 이후 단계에서는 모델 호출이 가능하다. 중간에 멈추면 새 결과를 따른다. 게시 중 중단은 같은 입력으로 복구하며 이미 기록한 답을 중복 추가하지 않는다.
4. 한 항목의 대상을 여러 레코드 중에서 정해야 하면 진단에 나온 후보 중 승인된 단일 ID만 해당 답의 `record_ref`에 넣는다. 여러 레코드를 바꾸는 설계, 기존 규칙 대체, 승인된 요구 변경은 아래 수동 경로를 사용한다. 요구 변경은 design 결정과 `request.amendments`가 필요하다. 기존 초안은 자동으로 덮지 않는다.

`INSPECT_IMPACT`는 조회 전용이다. `APPROVE_PLAN`은 계획 전체를 제시하고 해당 ID의 승인을 받은 뒤에만 실행한다. 세션·근거가 불명확하거나 알 수 없는 중단이면 현 상태를 보존하고 멈춘다. `NO_PROGRESS`는 같은 사유의 재실행을 중지하라는 표지다. 원래 종료 코드와 reason을 유지한다. 입력·전제·세션·증거가 달라지면 러너가 기존 게이트를 다시 평가한다. 이 표지는 승인이나 검증 성공의 근거가 될 수 없다.

## 사용자 답 기록 — `--record-decision` (부분 기록·수동 반영)

일부 답만 먼저 받았거나 복합 변경을 직접 작성할 때는 합의 정책 blocker(`ASK_USER`)와 gap(`UNDECIDED`·`REVIEW_DOC_GAP`) 답을 다음 순서로 기록한다.

1. `next_action.input`이 가리키는 파일을 복사한다. 이전 기록에는 `run-state.json`의 `detail` 끝에 `입력:` 뒤 JSON이 있다. event의 kind·target·지문(`fingerprint`)과 미답 key를 보존한다.
2. `<답>` 을 사용자가 실제로 정한 답으로 바꿔 `.agent-work/` 아래 파일로 저장한다(작업 트리에 두면 source 가 바뀐 것으로 보아 gap 의 답을 받지 않는다). 사용자가 답하지 않은 항목은 `answers` 에서 뺀다(나중에 같은 명령으로 기록한다). 러너도 오케스트레이터도 사용자 대신 답하지 않는다.
3. `feature-run.sh --feature <id> --record-decision <입력 파일>` 을 실행한다.
4. 결정을 계약 초안으로 반영하고 일반 실행을 한다(reason 절의 안내대로).

```json
{"version":1,"feature_id":"<id>","event":{"kind":"ESCALATION","target":"impl","fingerprint":"<출력된 값>"},"answers":[{"key":"B-01","answer":"<답>"}]}
```

질문·선택지·`scope`·`link`·`id`·`recorded_at` 은 러너가 대기 체크포인트에서 채우므로 입력에 쓰지 않는다. `answers` 항목에 더 쓸 수 있는 필드(`source_kind`·`scope_extension`·`replaces`)와 입력·기록의 계약은 `references/pipeline-contracts.md` 의 "사용자 답 기록 입력" 이다.

결과는 exit 0 `DECISION_RECORDED`(새 줄 기록) 또는 `DECISION_UNCHANGED`(같은 답이 이미 있어 추가 없음), 거부는 exit 3 `DECISION_INPUT_INVALID` 다. 한 입력의 답은 모두 기록되거나 하나도 기록되지 않는다.
이 명령은 기록만 한다 — 모델을 부르지 않고, `run-state.json`·`last-result.json`·체크포인트·정본을 바꾸지 않으며, 합의 통과·gap 해결·범위 확장 적용은 다음 일반 실행이 종전 규칙으로 판정한다.

체크포인트에 질문이 없는 새 사용자 결정은 정본 수용 뒤 PARENT_QUESTION으로 먼저 등록하고 실제 답과 영향 계획을 처리한다. 최초 정본 수용 전 초기 요구 확인만 Phase 0 기록 절차를 따른다. 구현 리뷰 교착(`REVIEW_ESCALATION`)은 `--review-resolution` 이다.
원장에 질문 답을 직접 append 하지 않는다. 원래 질문·link.key와 이벤트 지문을 러너가 결속한다.

## 종료 상태별 행동 (reason 마다 절 하나)

**다음 단계의 근거.** 사용자에게 알리는 다음 단계는 가장 최근 러너 결과(`[FEATURE-RESULT]`)와 그 `다음(지금 상태 기준): …` 줄, run-state 에서만 정한다. 계약 변경 계획의 일부 줄(예: '재합의: 이 변경으로 없음')이나 이전 출력으로 정하지 않는다. 이 셋이 서로 어긋나거나 없으면 읽기 전용 `--contract-impact` 를 실행해 그 결과를 따르거나, 다음 단계를 '미정 — 다음 일반 실행이 정한다'로 보고한다.
`--supersede-doc-gap` 의 결과(`DOC_GAP_SUPERSEDED`)와 `--contract-change-apply` 의 결과(`CONTRACT_CHANGE_APPLIED`)는 진행하지 않고 상태만 바꾸므로 detail 끝에 그 다음 줄을 붙인다. `--contract-impact` 의 합의 줄도 같은 판정이다: 순수 ASK_USER의 모든 정책 답과 전제·문서 반영이 맞는 대기는 검증자 없는 수리로, 혼합 리뷰는 독립 기술 재검증으로, 디자이너 차례의 합의는 첫 역할 미정으로 보인다.

구현 계약을 쓰거나 고치는 반환이면 `[SKILL REFERENCE]` 줄 끝에 `[CONTRACT PLAN]` 경로가 붙는다. 초안을 고치기 전에 그 파일을 읽는다(형식과 붙는 반환: `references/pipeline-contracts.md` 의 "계약 작성 계획"). `unavailable` 이면 사유를 고치거나, `config.sh` 의 검사 설정을 직접 열어 확인한다.

### `DONE` — exit 0

Phase 2 보고

### `DESIGN_MISSING` — exit 3 `NEED_DOCS`

계약 정본(`feature-contract.json`)도 초안(`contract-draft.toon`)도 없다. Phase 0 의 2·3 대로 `.agent-work/request.txt`(사용자 요구 원문, 최초 1회 뒤 불변)와 stage DESIGN 초안 `.agent-work/contract-draft.toon`(템플릿 `templates/feature-contract.toon` 기준, request·design 절)을 쓴 뒤 재실행 — 러너가 시작 때 초안을 검사·수용해 정본으로 만들고 설계 합의를 돈다

### `IMPL_DOCS_MISSING` — exit 3 `NEED_DOCS`

설계 합의 완료(정본 stage DESIGN, design 수용). `feature-run.sh --feature <id> --contract-draft` 로 현재 정본을 TOON 초안으로 받아(`contract-draft.toon` + 기준 sha `contract-draft.base`) "구현 계약 작성"(`references/impl-docs.md`) 대로 stage IMPL 과 implementation·approach·units 절을 채운 뒤 재실행 — 수용되면 impl 합의로 간다.
범위(`feature-scope.json`)·구현 단위(`implementation-units.json`)는 작성 대상이 아니다 — 러너가 워커 진입 때 정본에서 projection 으로 만든다

### `ASK_USER` — exit 2 `NEED_USER`

검증자가 문서 재작성으로 풀 수 없다고 판정(허용 범위 밖 공용 컴포넌트 수정 필요, 또는 제품 정책 선택). `state.json.review`의 해당 이슈 `user_question`과 `options`를 **그대로** 사용자에게 전달. 러너는 `user-escalation-resume-<stage>.json`(WAITING_USER
— 마지막 리뷰 경로·내용 해시·질문/기술 blocker 분리·발생 시점 지문)을 남긴다. 실제 `ASK_USER` 항목만 사용자에게 전달한다. 동일 리뷰의 `REVISE_DOC`는 원본 리뷰에 그대로 보존하고 답으로 만들지 않는다. 모두 답하면 `--apply-decision`으로 적용한다. 입력의 `event.kind` `ESCALATION`, target과 fingerprint는 러너 출력 그대로다. 일부 답·복합 변경은 `--record-decision`과 계약 초안을 쓴다. 단일 정책만 있던 이벤트는 기존 `USER_RESOLVED`(검증자 PASS 가 아니다)로 진행한다. 혼합 이벤트는 `POLICY_RESOLVED`에 정책 답을 보존하고 기술 주장에 대한 독립 검증을 한다. 답이 없으면 모델 호출 0회로 대기한다.

수동 반영 시 결정 내용을 해당 단계의 절에 반영하고 `user_decision_refs`로 현재 정책과 결속한다. 새 선택이 요구나 외부 계약을 변경하면 기존 request.amendments 경로를 쓴다. 대기 중 동결 입력·원장 앞부분·원본 리뷰·검증 계약이 달라진 경우 기존 질문을 다른 입력으로 옮기지 않고 정상 재합의한다.

### `TECHNICAL_REPAIR_REQUIRED` — exit 3 `NEED_DOCS`

설계/구현 계약의 실제 기술 blocker가 한도 또는 교착(`DEADLOCK` / `MAX_ROUNDS_EXCEEDED`)에서 해결되지 않았거나 복구 가능한 candidate 거부의 재시도가 소진되었다. `state.json.review`와 `consensus-technical-<stage>.json`의 실제 진단·지문을 확인한다. 사용자 정책 질문이나 USER_RESOLVED가 아니다. 입력·예산이 동일하면 모델 호출 0회로 다시 멈춘다. 허용된 초안에 기술 근거에 맞게 수정하거나 별도 비용 판단이 필요한 경우 사용자에게 추가 검증 예산을 구체적으로 제시한다. `MAX_SPEC_TECHNICAL_REPAIR_ROUNDS=1`은 독립 복구 예산이며 실제 candidate 변경과 blocker 내용 진전이 있는 경우에만 추가 수정·검증 한 번을 허용한다. 0이면 자동 추가 복구를 하지 않는다.

### `DEADLOCK` / `MAX_ROUNDS` — 기존 합의 상태(이전 런타임)

새 러너는 순수 기술 blocker를 `TECHNICAL_REPAIR_REQUIRED`로 처리한다. 이미 확정된 사용자 정책·실제 BLOCK 리뷰를 임의로 변경하지 않는다. 이전 런타임의 미결 기술/혼합 질문을 그대로 사용자 승인으로 바꾸지 않는다. 구현 리뷰의 교착과 한도는 기존 `REVIEW_ESCALATION` 절을 따른다.

### `PARENT_DECISION_PENDING` — exit 2 `NEED_USER`

러너 질문 밖에서 부모가 새 제품 결정을 물어야 한다면 **질문 전** 기존 worktree에 `--record-decision <입력 JSON>`으로 등록한다. 다음 형식의 action만 사용한다.

```json
{"version":1,"feature_id":"example","event":{"kind":"PARENT_QUESTION"},"operation":"register","scope":"impl","question":"실제 질문 원문","options":["선택지 A","선택지 B"]}
```

출력 fingerprint와 동일 질문을 사용자에게 전달한다. 받은 답은 `operation:"answer"`, `event:{"kind":"PARENT_QUESTION","fingerprint":"실제 출력 지문"}`, `answer:"실제 답 원문"`으로 제출한다. 기존 version/feature_id는 그대로 유지하고 question/options/scope는 반복하지 않는다. 답은 별도 후보에 보존하고 원장에 직접 추가하지 않는다.

`operation:"plan"`(답 필드 제외)을 제출하면 후보 원장과 editable `.agent-work/parent-decision/draft.toon`의 경로 및 새 UD id를 알려 준다. 관련 정책과 일관되게 수정한 뒤 같은 명령으로 검증·영향 계획을 산출한다. 외부 계약 변경은 request.amendments와 기존 범위 승인을 따른다. 안전한 pre-worker 후보는 일반 수용 게이트로 진행한다. 보호 상태는 정확한 계획 ID를 사용자에게 보이고 기존 `--contract-change-apply` 승인을 사용한다. 다른 계획에 승인을 재사용하지 않는다.

기존 native 요청의 DISPATCHING/DISPATCHED/RESULT_READY는 옛 계약으로 기존 결속 검사와 함께 결과를 수용한다. PREPARED는 질문 대기 중 새로 dispatch하지 않는다. 미전송 요청의 변경이 필요하면 기존 명시적 계획의 discard 절차를 적용한다. 원장·정본·요청을 직접 고치거나 원복하지 않는다. 계약이 달라졌으나 사용자 질문의 의미와 답이 동일함을 근거로 확인하면 fingerprint 그대로 `operation:"rebase"`로 이전 후보·승인을 보관하고 새 영향 계획을 만든다. 질문을 철회하려면 fingerprint 그대로 `operation:"cancel"`을 제출한다. 적용을 시작한 뒤에는 기존 계약 변경 복구 절차를 따른다.

### `UNDECIDED` — exit 2 `NEED_USER`

워커 미결정의 `kind`를 구분한다. 제품 정책 선택인 `USER_DECISION`은 항상 사용자에게 남긴다. unit 워커의 `DOC_GAP` 중 승인된 구현 근거의 정확한 인용만 러너가 문서 누락으로 처리한다. 판정 기준은 `references/pipeline-contracts.md`의 ‘승인 근거 재사용’에 있다. 선택지·충돌·경로 확장·불충분한 근거가 있으면 자동으로 정하지 않는다.
러너는 `doc-gap-resume.json`에 발생 시점 source tree·정본 스냅샷·pending gap 목록을 남긴다. 미답 항목의 `decision_needed`·`options`·위치를 그대로 전달하고 실제 답을 `--apply-decision`으로 적용한다. 수동 반영은 `--record-decision`으로 기록하고 초안을 작성한다(위 "사용자 답 기록" — `event.kind` `DOC_GAP`, key는 출력된 `<unit id>#<n>` 또는 `@N`이 붙은 값 그대로다).
수동 반영 시 그 결정을 담은 approach DEC를 추가·수정하고 `resolved_gap_refs`에 gap key를 넣어 재실행한다. 동일한 unit에서 검증자·디자이너 재합의 없이 워커를 재개한다.

**순수 필수 경로 누락** — 워커가 승인된 REQUIRED 결정이 이미 요구하는 경로가 unit scope 에 없다는 것만으로 막혀, 그 정확한 경로·unit·근거 레코드의 범위 확장 하나를 낸 gap — 이면 고정된 설계를 다시 선택지로 내지 않고 계약을 어기는 우회도 제안하지 않는다. 사용자에게는 **그 정확한 범위 확장의 승인만** 묻고 아래 범위 확장 절차로 잇는다. 실제 정책 선택·외부 변경·금지 경로·영향이 불분명한 gap 은 종전대로 멈추고 승인받는다.

**unit 워커 gap의 범위 확장**은 사용자가 정확한 파일 목록과 소유 unit을 승인한 뒤 해당 답에 `"scope_extension":[{"unit":"<unit id>","paths":["<경로>",…]},…]`를 한 번 적는다. `--apply-decision`이 요청을 만들고 기존 승인 대조·보호 경로·외부 변경·적용 검사를 거친다. projection이나 정본 changes를 손으로 고치지 않는다. 아래 세 단계는 **기록 전용 명령으로 수동 처리할 때만** 필요하다.

1. 요청 파일 `.agent-work/doc-gap-scope-extension.json` 에 `{"version":2,"gap_tag":"<detail 의 key>","gap_impl_fingerprint":"<detail 의 값>","unit_files":{"<gap unit id>":["<저장소 상대 경로>",…],"<진행 흔적 없는 뒤 unit id>":[…]}}` 를 쓴다.
2. 그 gap 의 답에 같은 목록을 `"scope_extension":[{"unit":"<unit id>","paths":["<경로>",…]},…]` 로 담아 `--record-decision` 으로 기록한다(이 목록이 사용자 승인의 기록이다). 요청과 목록이 다르거나, 요청 없이 승인만 있거나, 요청이 있는데 승인이 없으면 기록되지 않는다.
3. approach DEC 를 동기화하고 재실행한다.

러너가 검증해 적용한 확장을 projection 에 **경로 추가만**으로 합치고(원본·lock 이 같은 바이트가 된다) 검증자·디자이너·impl 재합의 없이 그 unit 부터 이어 간다 — gap unit 워커는 `[CHANGED CONTRACT]` 로 추가 파일을 받는다.
허용: gap unit 키(필수)와 아직 진행 흔적이 없는 뒤 unit 에 정확한 파일 경로를 더하기(feature-scope 의 `files` 에도 같이 더해진다).
불가: 기존 경로 제거·`new_file_roots`·unit 순서/분할/targeted test 변경, 완료·진행 중인 다른 unit, 하네스 게이트·VCS 영역(`.agent-work`·`.git`·`.codex`, `.claude` 의 hooks·settings·agents·`ALLOW_*` 플래그, 지금 실행 중인 스킬 디렉터리 — 그 밖의 `.claude` 경로와 러너 사본으로 고치는 스킬 소스는 허용)·gitignore 된 경로·디렉터리·제어 문자(탭·줄바꿈 등)가 든 경로·conventions 파일·검사 정책 입력(테스트·검사 명령과 **모든 unit 의 `targeted_test`** 가 가리키는 파일, `UNIT_CHECK_POLICY_PATHS`).
검사 정책 입력은 명령을 실행하지 않고 문자열로만 판정한다(따옴표·`./`·저장소 루트 절대경로·`$VAR/`·`$(…)/` 표기도 같은 파일) — 명령이 간접으로 읽는 설정이나 계산된 경로는 `config.sh` 의 `UNIT_CHECK_POLICY_PATHS` 에 선언해야 막힌다(Unit 정적 검사를 쓰지 않으면 그 선언으로 재검증이 늘지는 않지만, 설정값은 native 요청의 검사 입력 지문에 들어가므로 요청 대기 중에 바꾸면 그 요청이 낡는다).
적용 기록은 `doc-gap-resume.json` 의 `scope_extension` 이고(다음 gap 체크포인트로 `prior_scope_extensions` 승계) 요청 파일은 `doc-gap-scope-extension.used.<ts>.json` 으로 소비된다.
승인 지문은 기록(`APPLYING`) 때 한 번 정한다 — 중단 뒤 재실행은 기록된 해시로 이어 가되, 기록 뒤 정본의 implementation 절·그 gap 의 답 USER_DECISION(승인 목록 포함)이 바뀌었으면 이어 적용하지 않는다. 하네스 게이트·conventions·검사 정책·디렉터리·gitignore 판정은 재개(`APPLYING`·`APPLIED`)마다 지금 설정·무시 규칙(`.gitignore`·`.git/info/exclude`)으로 다시 보고, 추가 경로를 막아야 하면 이어 적용·요청 소비·수리를 하지 않는다. `git check-ignore` 가 0/1 이 아닌 종료(심볼릭 링크 아래 경로 등)면 무시되지 않은 경로로 보지 않고 `ENV_ERROR` 로 멈춘다.
확장은 답을 기다리는 unit 워커 gap 에만, 체크포인트마다 한 번이다 — 리뷰·review-gap·verify 의 gap 이나 분할·범위 자체를 바꿔야 하면 종전대로 impl 재합의다.
러너는 결정이 검증을 약화하는지 판정하지 않는다(추가 파일의 변경은 전체 리뷰 diff 에 그대로 들어간다) — 규칙·검사 설정을 완화하는 결정이면 그 점을 사용자에게 분명히 확인한다

### `REVIEW_DOC_GAP` — exit 2 `NEED_USER`

리뷰어가 `DOC_GAP` issue(UNDECIDED_APPROACH 등)를 냄 — 구현 리뷰 시점에 드러난 미결정 solution shape. 같은 리뷰에 `FIX_CODE` 가 섞여 있어도 수정자를 먼저 돌리지 않고 리뷰 전체를 체크포인트한 뒤 돌아온다. `doc-gap-resume.json` / detail 의 issue id·`user_question`·`options`·basis/code refs·`impact` 를 **그대로** 사용자에게 전달(리뷰어는 우열을 고르지 않는다).
기본은 `--apply-decision`이다. 수동 반영 시 답을 `--record-decision` 으로 기록(위 "사용자 답 기록" — `event.kind` `DOC_GAP`) → 초안으로 approach DEC 최소 동기화(`resolved_gap_refs` 에 gap key) → 재실행. gap key 는 detail·`doc-gap-resume.json` 의 `gaps[].key` 에 표기된 값을 **그대로** 쓴다:
리뷰어 issue id 는 리뷰마다 `R-01` 부터 다시 시작하므로, 그 key 가 이미 쓰였으면(원장 link·정본 `resolved_gap_refs`·앞선 해결 기록) 러너가 `R-01@2` 처럼 `@N` 을 붙여 서로 다른 리뷰의 같은 id 를 구분한다 — 앞 gap 의 답은 새 gap 의 답으로 인정되지 않는다.
**러너는 `resolved_gap_refs` 에 그 gap key 가 있는 DEC 의 추가·수정만 그 gap 의 해결로 인정한다** — 다른 레코드 변경이나 key 없는 DEC 변경은 `DOC_GAP_SCOPE_EXCEEDED` 로 멈춘다.
gap 과 무관한 레코드는 이 경로에서 고치지 않는다. 재실행은 검증자·디자이너·impl 재합의 없이 **review-gap 워커 1회**(`prompts/worker-review-gap.md`: DOC_GAP 은 사용자 결정 그대로 구현 + 같은 리뷰의 FIX_CODE 를 함께 해결, 새 설계 선택 금지, 기존 `run_worker` 의 scope/index/baseline/manifest/write-set 게이트 그대로) → 새 attempt 의 리뷰로 간다.
워커가 또 새 gap 을 내면 다시 `UNDECIDED` 로 돌아온다(자동 루프 없음)

### `REVIEW_ESCALATION` — exit 2 `NEED_USER`

구현 리뷰가 `DEADLOCK`(같은 이슈가 내용 변화 없이 2라운드 연속) 또는 `MAX_ROUNDS_EXCEEDED`(`MAX_IMPL_ROUNDS` 안에 승인 실패)로 멈췄다. **합의 단계의 `DEADLOCK`/`MAX_ROUNDS` 와 다른 상태다.**
`link.kind=ESCALATION` 답이나 다른 USER_DECISION 을 `decisions.jsonl` 에 쓰지 않는다 — 그 줄은 계약 결정이라 impl 합의 지문을 바꾸고 완료 unit 의 영향 확정·재합의를 부른다.
러너는 `review-escalation-resume.json`(WAITING_USER — 마지막 리뷰 경로·내용 해시·이슈 사본, 에스컬레이션 ID, 발생 시점의 source·index·합의 입력·리뷰 계약 문서·완료 unit 기록 지문)과 입력 템플릿 `review-resolution.template.json` 을 남긴다.
답 없이 재실행하면 모델 0회로 같은 사유로 멈춘다(새 리뷰 attempt 를 열지 않는다). detail 의 이슈마다(id·required_outcome·코드 위치) 사용자에게 처리를 묻는다. 선택지는 다섯이다.

- `FIX`: 지적을 받아들이고 **현재 계약대로** 고친다. 수정자가 그 이슈의 required_outcome 만 고치며, 세부 방식은 현행 계약·conventions 안에서 수정자가 정한다.
- `DISPUTE`: 지적이 현재 계약·코드·diff 에 비추어 틀렸다는 이의다. `evidence`(근거가 되는 현재 계약·코드 위치와 이유)가 필수다. 강제 승인·이슈 삭제가 아니다 — 새 리뷰어 세션이 근거를 받아 독립 재판정하고, 여전히 계약 위반이면 승인하지 않는다.
- `CONTRACT_CHANGE`: 요구·외부 동작·material 구현 계약·범위를 실제로 바꾼다. 리뷰 결정으로 처리하지 않고 기존 계약 변경 절차(요구는 scope=design USER_DECISION + 초안의 `request.amendments`, 설계·구현 결정은 scope=design/impl USER_DECISION + `--contract-draft` 초안 반영)로 간다.
- `STOP`: 보류. 아무것도 기록하지 않고 대기 상태 그대로다.
- `ACCEPT_CURRENT`: 리뷰 승인 없이 **지금 코드를 수용하고 피처를 끝낸다.** 모든 issue 에 함께 답한다(섞으면 거부 — 일부만 받아들이려면 나머지를 FIX/DISPUTE 로 먼저 해결한다). 리뷰 APPROVE·DONE 이 아니다.
  묻기 전에 사용자에게 미해결 issue 전체(id·required_outcome·코드 위치)와 그 위험, 리뷰 미승인이라는 사실, 원본 반영은 별도 결정이라는 것을 보인다. "리뷰를 그만하자"·STOP 은 수용이 아니다.
  수용되면 러너가 모델 호출 없이 정상 verify 와 같은 검사(`RISK_VERIFY_CMD` → `TEST_CMD`+`LINT_CMD`, 한도 `VERIFY_TIMEOUT_SEC`)를 에스컬레이션 당시 코드로 돌린다. 통과하면 tree 에 묶인 `user-acceptance.json` 을 쓰고 exit 0 `USER_ACCEPTED_UNAPPROVED` 로 끝난다(`references/done-finalize.md` 의 "사용자 수용" 절).
  실패·위반·시간 초과·검사가 작업 트리를 바꿈은 수정 턴 없이 `USER_ACCEPTANCE_VERIFY_FAILED`, 수용 뒤 코드·계약이 바뀌면 `USER_ACCEPTANCE_STALE` 이다. unit 정적 검사·targeted test 는 다시 돌리지 않고 기록에 `NOT_RERUN` 으로 남긴다.

리뷰어는 하네스가 통제하지 못하는 조건(커널 안에서 멈춘 write·외부 프로세스 등)의 절대 보장을 계약이 그 조건을 명시하고 코드가 깨는 통제 가능한 전제를 짚을 때만 FIX_CODE 로 낸다. 계약 자체가 불가능한 절대 보장이면 `DOC_GAP`(전제·기한 경계·초과 시 보고 결과를 묻는 질문)으로 낸다 — 그 답은 CONTRACT_CHANGE 경로다. 계약에 반하는 수정·면제는 FIX·DISPUTE 로 얻을 수 없다 — 원하면 CONTRACT_CHANGE 다. 선택적 `note` 는 비규범 메모다(수정자 입력에 참고로만 붙고 REQUIRED 를 바꾸지 않는다).
절차: 템플릿을 복사해 이슈마다 `action`(DISPUTE 면 `evidence` 도)만 채운다. `escalation_id`·`review_sha256`·`attempt`·`round`·`feature_id` 는 러너가 발급한 값 그대로 둔다. 그 파일을 `feature-run.sh --feature <id> --review-resolution <파일>` 로 넘긴다.

```json
{"version":1,"feature_id":"<그대로>","escalation_id":"<그대로>","attempt":1,"round":2,"review_sha256":"<그대로>",
 "resolutions":[{"issue_id":"R-01","action":"FIX"},{"issue_id":"R-02","action":"DISPUTE","evidence":"contract:DEC-003 — 이 순서를 요구하지 않는다"}]}
```

러너가 모델 호출 전에 검증한다: 필드·enum, feature·에스컬레이션 ID·attempt/round·리뷰 해시 일치, 이슈 집합이 정확히 같음(누락·중복·없는 id 거부), 원본 리뷰 불변.
FIX/DISPUTE 면 발생 시점 이후 source·index·합의 입력·리뷰 계약 문서·완료 unit 기록이 그대로인지도 본다. 하나라도 어긋나면 `REVIEW_RESOLUTION_INVALID` 다.
수용되면 `review-resolutions.jsonl`(append-only 원장)에 남고 이어서 진행한다. FIX 가 있으면 새 attempt 에서 **FIX 이슈만 담은 입력으로 수정자부터**, DISPUTE 만이면 새 attempt 의 리뷰어부터다(수정자 0회).
새 attempt 는 새 리뷰어 세션이고, 원본 리뷰가 직전 리뷰이며, 리뷰어 입력에 결정 출처(FIX id·DISPUTE 근거·메모)가 붙는다. 검증자·디자이너·완료 unit 워커는 부르지 않고 합의·unit 계약 지문도 바뀌지 않는다.
그 뒤는 기존 규칙 그대로다(수정자 뒤 Unit 정적 검사·빠른 검사 → 독립 리뷰 APPROVE → verify → DONE). 같은 blocker 가 또 막히면 **새 에스컬레이션 ID** 로 다시 멈춘다 — 결정 한 번이 새 attempt 한 번이고, 이전 답은 새 ID 에 쓸 수 없다.
같은 답을 다시 넘기면 다시 소비하지 않고 현재 상태에서 이어 간다. CONTRACT_CHANGE 를 넘기면 계약을 실제로 바꿀 때까지 `REVIEW_CONTRACT_CHANGE_PENDING` 으로 모델 0회 대기한다.
계약을 바꾸면 대기를 닫고(SUPERSEDED) 기존 재합의·영향 확정 경로로 간다 — 고치기 전에 `--contract-impact` 로 범위를 본다(리뷰 결정은 그 출력의 `■ 리뷰 결정` 에 계약 입력이 아닌 것으로 따로 나온다).
결정 없이 처음부터 새 리뷰를 원하면 `--new-review-attempt` 다 — 대기를 SUPERSEDED 로 닫고 새 attempt Round 1 이다.
대기 중에 계약 입력을 바꿨으면 detail 에 `[주의]` 로 바뀐 항목이 나온다. 의도한 변경이면 CONTRACT_CHANGE, 아니면 되돌린다(`decisions.jsonl` 은 append-only 라 추가한 USER_DECISION 은 CONTRACT_CHANGE 로만 처리한다).
러너가 만든 `review-escalation-resume.json`·`review-resolutions.jsonl`·`reviews/impl-attempt-*/review-resolution-*.json` 을 손으로 고치지 않는다.
리뷰 답을 USER_DECISION 으로 적었으면 그 줄은 계약 결정이다. 계약이 바뀌지 않았다는 것을 기계적으로 증명할 수 없으므로 자동으로 무효화하거나 리뷰 결정으로 바꾸지 않고, 러너가 내는 재합의·영향 확정 절차를 따른다.
대기 기록이 없는 과거 리뷰 중단 상태는 재실행이 종전대로 새 attempt Round 1 로 리뷰한다.

결정으로 이어진 attempt 가 코드 변경(빠른 검사 위반 수정 턴·review-gap 워커·사람의 수정)으로 끝나 새 attempt 가 열리면, 러너는 그 결정을 새 attempt 에 참고 이력으로 승계한다(`reviews/impl-attempt-NN/review-resolution-carry.json`). 리뷰어는 FIX·DISPUTE 이력과 근거를 받되 지금의 코드·계약으로 독립 판정한다 — 이력은 판정 근거가 아니고 자동 적용되지 않는다. 이력은 계약 변경 여부와 무관하게 참고 자료로 승계한다 — 이력 보존과 결정의 유효성은 별개다. 결정 이후 계약 입력(합의 입력·사용자 결정·리뷰 계약 문서)이 바뀌었으면(DOC_GAP 답 등) 바뀐 항목을 승계 기록(`contract_changed`)에 남기고 `[WARN]` 으로 알리며, 리뷰어 입력에 "각 결정의 근거를 현재 계약으로 다시 검토하고 충돌하는 과거 결정은 적용하지 않는다" 경고를 붙인다. `--new-review-attempt` 는 승계하지 않는다. 승계 기록은 합의·unit 계약 지문에 들어가지 않고, 그 attempt 의 리뷰 입력·승인 지문에만 들어간다.

### `USER_ACCEPTANCE_VERIFY_FAILED` / `USER_ACCEPTANCE_STALE` — exit 2 `NEED_USER`

리뷰 에스컬레이션에 `ACCEPT_CURRENT` 로 답한 뒤의 모델 없는 최종 검사에서 멈췄다. 결정은 원장(`review-resolutions.jsonl`)에 남고 대기 기록은 `ACCEPTED` 다. 워커·수정자·리뷰어는 부르지 않았고 승인 지문·리뷰 체크포인트는 쓰지 않았다.

- `USER_ACCEPTANCE_VERIFY_FAILED`: 위험도별 검증 위반·오류, `TEST_CMD`/`LINT_CMD` 실패·시간 초과·불명 종료, 또는 검사가 작업 트리를 바꿨다. 로그 경로는 detail 에 있다. 환경 원인(도구 미설치·의존성 누락)이면 해소하고 같은 명령으로 재실행한다 — 검사부터 다시 돈다. 코드를 고쳐야 하는 실패면 수용으로 끝낼 수 없다. 코드를 고치면 수용한 코드가 아니게 되므로(`USER_ACCEPTANCE_STALE`) 사용자에게 보고한다. 수용을 거두고 리뷰로 돌아가려면 사용자 확인 뒤 `--new-review-attempt`(수용을 SUPERSEDED 로 닫고 새 attempt Round 1 리뷰 — 유료), 처음부터면 `--new` 다. 검사를 통과해 확정된 수용(`USER_ACCEPTED_UNAPPROVED`)은 새 리뷰 시도로 닫지 않는다.
- `USER_ACCEPTANCE_STALE`: 수용 뒤 피처 범위 코드·작업 트리·index·합의 입력·리뷰 계약 문서·완료 unit 기록이 바뀌었다. 수용을 다른 코드로 옮기지 않는다 — 바뀐 것을 되돌리고 재실행하거나 사용자에게 보고한다.

### `REVIEW_RESOLUTION_INVALID` / `REVIEW_RESOLUTION_STALE` / `REVIEW_CONTRACT_CHANGE_PENDING` / `REVIEW_RESOLUTION_TAMPERED` / `REVIEW_ESCALATION_CORRUPT` — exit 2 `NEED_USER`

전부 모델 호출 0회이고 대기 기록·원장·체크포인트를 바꾸지 않은 채 멈춘다.

- `REVIEW_RESOLUTION_INVALID`: `--review-resolution` 입력을 받지 않았다. detail 의 진단(필드·ID·해시·이슈 집합·바뀐 전제)을 보고 템플릿에서 다시 만든다. 대기 중 바뀐 전제가 원인이면 되돌리거나(source), CONTRACT_CHANGE 로 답하거나(계약), `--new-review-attempt` 로 새 리뷰를 고른다.
- `REVIEW_RESOLUTION_STALE`: 수용한 FIX/DISPUTE 결정을 새 attempt 에 잇기 전에(수용 직후 중단 등) 전제가 바뀌었다. 과거 결정은 다른 소스·계약에 자동 적용되지 않는다 — 바뀐 것을 되돌려 재실행하거나 `--new-review-attempt`.
- `REVIEW_CONTRACT_CHANGE_PENDING`: CONTRACT_CHANGE 로 답했지만 계약 입력이 그대로다. 사용자와 확인한 변경을 기존 계약 변경 절차로 반영한 뒤 재실행한다.
- `REVIEW_RESOLUTION_TAMPERED`: 편집 역할(수정자·워커·디자이너) 호출 중 리뷰 결정 기록이 바뀌었거나, attempt 연결 기록이 원장과 맞지 않는다. 그 호출의 결과(세션·결과 수용)는 받지 않았고 코드 변경은 원복하지 않고 보존했다. 리뷰 결정 기록을 호출 전 상태로 되돌리면(`review-resolution.guard.json` 이 기대 해시를 든다) 재실행이 이어지고, 보존된 변경은 기존 부분 실행 규칙대로 다음 리뷰어가 판정한다. 자동 복구 없음.
- `REVIEW_ESCALATION_CORRUPT`: `review-escalation-resume.json` 이 있는데 읽을 수 없다(JSON 손상·버전 불일치·알 수 없는 `next_step`). 대기 없음으로 보면 결정 없이 새 유료 리뷰로 넘어가므로 `--new-review-attempt` 도 받지 않고 멈춘다. `reviews/review-escalations/` 의 이전 사본과 `review-resolutions.jsonl` 원장과 대조해 복구한 뒤 재실행한다. 자동 복구 없음.

### `DOC_GAP_SOURCE_CHANGED` — exit 2 `NEED_USER`

사용자 답을 기다리는 동안(또는 review-gap 워커 호출 직전, 또는 완료 기록된 review-gap 워커 결과를 재사용하려는데 현재 tree 가 그 after tree 와 다름, 또는 REVIEW_PENDING 재개인데 리뷰가 아직 진행되지 않은 상태에서 tree 가 그 after tree 와 다름
— 리뷰 루프가 이미 진행됐으면(수정자 등) tree 는 `review-impl.json` 의 지문이 판정한다, 또는 해결된 미결정을 전달하는 unit 워커 재개 턴 직전) source worktree 가 DOC_GAP 발생 시점 tree 와 달라짐. 기존 리뷰·워커 결과를 조용히 재사용하지 않고 멈춘다(자동 restore 없음).
`.agent-work` 의 원장·정본 변경은 source 변경이 아니다. 사용자가 ① 그 tree 로 명시적으로 되돌리고 재실행하거나 ② 변경을 유지하려면 사용자 승인 뒤 `--supersede-doc-gap <대상>`(detail 이 그대로 보인다 — `--contract-impact` 로도 확인)으로 체크포인트를 닫고 재실행한다(새 리뷰 필요 — 이때 impl 지문이 stale 이면 impl 재합의를 거친다). `doc-gap-resume.json` 을 옮기지 않는다 — 적용된 범위 확장이 있으면 그 근거가 사라져 다음 실행이 `CHECKPOINT_MISSING` 으로 되돌리라고 한다

### `CONTRACT_DRAFT_INVALID` — exit 3 `NEED_DOCS`

오케스트레이터의 계약 초안(`contract-draft.toon`)을 러너가 시작 때(G1) 수용하지 않았다 — TOON decode·스키마·canonical, 기준 sha(`contract-draft.base`)와 현재 정본 대조, 관계 검사(dangling·소유·근거 줄 범위·placeholder·`ID_FEATURE_MISMATCH` 등), 소유권(동결된 request 절 수정, DOC_GAP 대기 중 gap 밖 변경) 중 하나에 걸렸다.
정본·`contract-state.json`·원장은 그대로이고 초안도 그대로 남는다. detail 의 앞 진단(규칙 코드·pointer·ID)과 전체 진단 `contract-draft.rejection.json` 을 보고 초안을 고친 뒤 재실행한다(모델 0회). base 가 낡았으면 `--contract-draft` 로 새 초안을 받아 변경을 다시 넣는다

`CHANGE_*`·`DECISION_*` 규칙(파일 연산·`change_refs`·DELEGATED 소유 unit)은 `references/impl-docs.md` 2번·3번, `CONTRACT_VERSION_REQUIRED` 는 `references/pipeline-contracts.md` 의 "계약 문서 버전" 대로 고친다. `CHANGE_DELETE_DENIED` 는 표기만 바꿔 넘기지 않는다 — 삭제가 꼭 필요한 요구면 사용자와 수행 계획을 정한다(impl-docs "파일 삭제가 필요할 때").
`CHANGE_REQUEST_SOURCE` 는 이 피처가 자기 요구 출처 파일을 고치려 한다는 뜻이다(진단에 경로와 출처 ID). 고치면 설계·구현 합의가 무효가 되므로, 요구를 바꾸지 않는 별도 문서로 옮겨 출처로 쓰거나 그 수정을 `changes` 에서 빼고 finalize 뒤에 한다.
`EVIDENCE_MISSING_FILE` 의 문구가 git ignore 를 말하면 파일은 있지만 워커 진입 기준선 tree 에 들어가지 않는다. 그대로 두면 워커 진입이 거부하므로 근거에서 빼고 그 사실을 `reason` 이나 문장에 적는다. 두 진단은 초안·디자이너 candidate 수용과 `--contract-impact` 미리 보기에서만 나온다

규칙이 `CONTRACT_PREFLIGHT_VIOLATION` 이면 구조가 아니라 프로젝트의 계약 preflight(`config.sh` 의 `CONTRACT_PREFLIGHT_CMD`)가 계약 오류로 판정한 것이다. 진단의 `id`(레코드)·`path`·`check`(관련 검사)·message 대로 계약을 고친다. 검사 대상에서 파일을 빼거나 검사 정책을 바꿔야 풀리는 진단이면 사용자 승인을 먼저 받는다 — 하네스는 어떤 파일도 스스로 제외하지 않는다

### `CONTRACT_INVALID` — exit 3 `NEED_DOCS`

수용된 정본이 단계 게이트(design 진입 `check --stage DESIGN`, impl 진입 `check --stage IMPL`, 워커 진입 `--baseline-tree`)나 실행 projection 생성을 통과하지 못했다 — 예: design 절만 바꾼 초안은 수용되지만 downstream(implementation·approach·units)이 stale 이 되어 impl 게이트에서 멈춘다. 검증자·워커 호출 전이다(모델 0회).
`--contract-draft` 로 초안을 받아 detail 의 진단대로 고친 뒤 재실행한다

### `DECISION_JOURNAL_INVALID` — exit 3 `NEED_DOCS`

원장 `decisions.jsonl` 에 새로 append 된 줄을 받을 수 없다 — USER_DECISION 스키마·id 중복·link 형식 위반, `WORKER_GAP`·`REVIEW_ISSUE` 답의 scope 가 `impl` 이 아님(`JOURNAL_LINK_SCOPE`), 질문·답·선택지가 `<답>` 같은 꺾쇠 플레이스홀더 그대로(`JOURNAL_PLACEHOLDER`). 원장에 새로 쓸 수 있는 줄은 오케스트레이터의 USER_DECISION 뿐이다(DISPOSITION 은 러너만 붙인다). 기록된 앞부분은 그대로다 — 오케스트레이터가 자기 새 줄만 고친 뒤 재실행한다

### `DECISION_CONTRACT_CONFLICT` — exit 3 `NEED_DOCS`

자동으로 덧붙이면 양립하지 않을 수 있는 규칙이 있다. `RECONCILE_CONTRACT`에는 재실행 명령이 없다. 새 답이나 초안, 범위 확장 요청은 게시되지 않았다. 기존 대기 체크포인트와 이미 기록한 답은 유지된다. 판정 범위는 `references/pipeline-contracts.md`의 ‘답 적용 입력’을 본다.

1. 진단의 `key`로 원문 질문·답을 찾고 `target`으로 대상 레코드를 찾는다. `id`가 가리키는 규칙·기존 결정·같은 묶음의 답·blocker와 비교한다. 예를 들어 게스트 편집을 허용하는 문장 뒤에 게스트 편집을 금지하는 답을 추가하면 두 규칙이 함께 남는다. 기존 답을 그대로 반복 제출하거나 표현을 바꿔 우회하지 않는다.
2. 승인 범위가 분명하면 위 ‘사용자 답 기록’ 절의 `--record-decision`으로 미기록 답만 기록한다. 기록용 사본에서 자동 대상 선택용 `record_ref`는 뺀다. 이미 기록한 답은 다시 묻지 않는다. 정본에서 수동 초안을 받아 영향을 받는 규칙과 결정 참조를 일관되게 수정한다. 판정에 필요한 적용 대상이나 예외가 불명확할 때만 그 차이를 사용자에게 묻는다.
3. 요구·외부 동작을 바꾸는 답은 `references/phase0-design.md`의 요구 변경 절차로 처리한다. design 결정과 `request.amendments`가 필요하다. 대기 중인 gap의 허용 범위를 넘으면 `DOC_GAP_SCOPE_EXCEEDED` 절을 따른다. 승인된 초안은 일반 실행으로 검증한다.

### `DECISION_INPUT_INVALID` — exit 3 `NEED_DOCS`

입력 검사를 통과하지 못해 모델을 호출하지 않았다. `--apply-decision`은 미답 key·대상 후보·기존 초안·범위 진단을 확인하고 문제를 고친 뒤 실행한다. `--record-decision` 거부는 원장·체크포인트·`run-state.json`을 바꾸지 않는다. 같은 잘못된 답을 반복 제출하지 않는다.
`event.fingerprint` 가 이 대기의 것이 아니면 다른 질문에 받은 답이다. 지문만 바꿔 내지 말고 옵션 없이 러너를 실행해 새 질문과 입력을 받은 뒤 사용자에게 확인한다. source worktree 가 gap 발생 시점과 다르면 입력이 아니라 작업 트리를 확인한다(`DOC_GAP_SOURCE_CHANGED` 절).

- 다른 피처, 이미 처리됐거나 대체된 이벤트, 낡은 지문, 전제가 깨진 대기: 일반 실행으로 지금 상태를 다시 받아 거기 출력된 입력을 쓴다. 답을 옮겨 쓰기 전에 질문이 같은지 확인한다.
- 이벤트에 없는 key·중복 key, 빈 답·플레이스홀더, 모르는 필드: 출력된 입력을 다시 복사해 답만 바꾼다.
- 이미 다른 답이 있음: 사용자가 답을 바꾼 것이 맞는지 확인한 뒤에만 detail 의 id 를 `replaces` 에 넣는다.
- 원본 리뷰와 대기 기록이 다르면 중단하고 근거를 보존한다. 질문 지문이 같아도 blocker가 인용한 계약이나 리뷰 gap의 경로가 바뀌면 자동 반영하지 않는다. 대상 ID를 바꾸거나 체크포인트를 수동 편집하지 않는다.
- 승인 목록과 범위 확장 요청이 다름: detail 의 두 목록을 사용자에게 보이고 어느 쪽이 맞는지 확인받는다. 목록을 맞추려고 승인되지 않은 경로를 넣지 않는다.

### `DECISION_JOURNAL_TAMPERED` — exit 2 `NEED_USER`

원장 `decisions.jsonl` 의 기록된 앞부분(`contract-state.json` 의 `journal.lines`·`prefix_sha256`)이 바뀌었다 — 원장은 append-only 다. 중단된 수용(marker)을 복구하다 발견해도 같다(disposition 을 붙이지 않고 marker 를 남긴다 — 되돌린 뒤 재실행하면 마저 끝낸다). 자동 복구 없음. 사용자에게 알리고 바뀐 줄을 원래대로 되돌린 뒤 재실행한다. 결정을 바꾸려면 기존 줄을 고치지 않고 새 답을 기록한다(열린 대기의 답이면 `--record-decision` 의 `replaces`)

### `CONTRACT_TAMPERED` — exit 2 `NEED_USER`

계약 정본 `feature-contract.json` 이 마지막으로 수용한 sha(`contract-state.json`)와 다르거나, 역할(워커·리뷰어·수정자·디자이너) 호출 중 정본·원장이 바뀌었다. 정본은 초안 수용으로만 바뀐다. 자동 원복 없음 — 정본을 수용한 바이트(또는 호출 전 바이트)로 되돌린 뒤 재실행한다. 같은 변경이 필요하면 `--contract-draft` 초안으로 다시 넣는다

### `REQUEST_SOURCE_CHANGED` — exit 2 `NEED_USER`

사용자 요구 원문 `request.txt` 가 수용 때 기록한 sha 와 다르다 — request.txt 는 최초 1회 뒤 불변이다. sha 는 첫 수용 때 한 번만 기록되고 이후 수용·중단된 수용 복구는 다시 찍지 않는다. 원문으로 되돌린 뒤 재실행한다. 요구 변경·추가는 scope=design USER_DECISION + 초안의 `request.amendments` 로 한다(design 합의부터 다시 돈다)

### `DESIGNER_CANDIDATE_REJECTED` — exit 2 `NEED_USER`

디자이너가 고친 candidate(`reviews/designer-candidate-<target>-round-NN.toon`)·disposition 파일을 러너가 수용하지 않았다 — decode·검사(downstream stale 포함)·소유권(DESIGNER: request 절 수정, impl 디자이너의 범위·units 변경 등)·disposition 형식 위반. 정본·원장은 그대로이고 합의 체크포인트는 `DESIGNER_PENDING` 이다.
진단은 `reviews/designer-candidate-<target>-round-NN.rejection.json` 과 `state.json` 에 있다. 사용자에게 보고하고 재실행하면 디자이너가 그 진단을 받아 다시 고친다(자동 재호출 없음). 검증자 요구 자체가 요구 변경을 필요로 하면 사용자 결정 경로(`ASK_USER`)로 다룬다

진단이 `OWNERSHIP_SCOPE_CHANGED` 하나뿐이면 재실행으로 풀리지 않는다. 디자이너는 범위를 바꿀 권한이 없어서 검증자가 범위 밖 파일을 요구하는 한 같은 거부가 반복된다. detail 이 더해지거나 빠지는 경로를 보인다.
- 그 경로를 사용자에게 보이고 승인받는다. 승인하면 `feature-run.sh --feature <id> --contract-draft --from-candidate <detail 의 candidate 경로>` 로 그 candidate 를 초안으로 쓰고 일반 실행한다. 디자이너를 다시 부르지 않고 새 계약의 검증자부터 돈다. 정본이 그 뒤에 바뀌었으면 명령이 거부한다.
- 거절하면 범위를 그대로 두고 검증자 요구를 푸는 방법을 사용자와 정해 `--contract-draft` 초안에 쓴다.

### `CONTRACT_PREFLIGHT_ERROR` — exit 2 `NEED_USER`

프로젝트 계약 preflight(`config.sh` 의 `CONTRACT_PREFLIGHT_CMD`, 명령·결과 계약은 `references/pipeline-contracts.md` 의 "프로젝트 계약 preflight")를 끝까지 실행하지 못했다. 통과·생략·계약 위반 어느 것도 아니다 — 후보 계약을 수용하지 않았고 정본·state·원장은 그대로다. detail 의 kind 와 `contract-preflight/check-NNNN.log`·`last.json` 을 사용자에게 보고한다.

- kind 는 `FAST_CHECK_ERROR` 의 것(`COMMAND_NOT_RUNNABLE`·`TIMEOUT`·`UNEXPECTED_EXIT`·`INVALID_CONFIG`·`WORKTREE_MODIFIED`·`INDEX_MODIFIED`)에 `RESULT_INVALID`(결과 JSON 이 없거나 형식이 틀림), `RESULT_INCONSISTENT`(종료 코드와 `FAIL` 항목이 모순), `PLAN_UNAVAILABLE`(명령에 줄 계약 작성 계획을 만들 수 없음 — 명령은 실행되지 않았다)이 더해진다.
- `WORKTREE_MODIFIED`·`INDEX_MODIFIED`: 명령이 파일이나 git index 를 바꿨다. 변경은 원복되지 않고 남아 있으며, 바뀐 경로(`last.json` 의 `modified_paths`)와 index 가 실행 전 상태로 돌아오기 전의 재실행은 명령·모델 0회로 다시 멈춘다. 사용자 확인 뒤 직접 되돌리고 명령에서 쓰기를 뺀다.
- 오케스트레이터 초안이면 초안이 그대로 남아 있다. 원인을 고친 뒤 재실행하면 같은 초안의 수용부터 다시 한다.
- 디자이너 candidate 면 candidate·disposition 파일과 그 옆의 기록(`reviews/designer-candidate-<target>-round-NN.preflight.json`)이 남아 있다. 세 파일을 고치지 않고 원인만 고친 뒤 재실행하면 **디자이너를 다시 부르지 않고** 그 candidate 의 수용부터 한다. 정본·candidate·disposition 중 하나라도 바뀌면 디자이너부터 다시 돈다.

하지 않는 것: 사용자 지시 없이 `CONTRACT_PREFLIGHT_CMD` 를 비우기, 결과 JSON·`contract-preflight/`·preflight 기록을 고쳐서 넘기기.

### `CONTRACT_CHANGE_APPROVAL_REQUIRED` / `CONTRACT_CHANGE_UNKNOWN` — exit 2 `NEED_USER`

보호 상태(워커 진입·처리 중인 native 요청·DONE)에서 변경 후보가 들어왔다. 러너는 원장 동기화·초안 수용 **전에** 변경 계획을 계산하고 멈췄다. 모델 호출은 0회다. 계획은 `.agent-work/contract-change/plans/<계획 ID>.json` 에 있다. 이 멈춤이 기다리는 계획은 `run-state.json` 의 이 멈춤 history 항목에 `plan{id, candidate_canonical_sha256, since}` 로 함께 남는다(멈춤과 같은 교체로 게시). `since` 는 바로 앞 항목이 같은 사유·같은 계획의 멈춤이면 그 대기의 처음 시각을 잇는다. 계획을 읽지 못하면 싣지 않을 뿐 멈춤은 같고, run-state 를 쓰지 않는 실행(`--record-decision` 등)은 싣지도 않는다. 러너는 읽지 않는다. Feature Watch 는 `applied.jsonl` 이 온전하고 그 안에 같은 계획 ID·후보 정본 sha 의 줄이 정확히 하나 있을 때만 이 대기를 적용됨으로 본다.

- 변경 후보는 둘이다.
  - 미수용 초안 `contract-draft.toon`.
  - 원장 ledger 뒤에 직접 붙인 `USER_DECISION` 줄.
- 다음은 후보가 아니다. 기존 경로가 판정한다.
  - 지금 기다리는 질문의 답 줄. 그 이벤트를 기록한 뒤(체크포인트의 `journal_lines` 뒤)에 붙었고, 질문의 key·`link.kind`·scope 가 같아야 한다.
    - DOC_GAP: 단계가 `WAITING_USER` 이거나, 수리로 고정한 지문(`WORKER_PENDING`·`REVIEW_PENDING`)이 지금도 유효해야 한다. 고정 뒤 붙인 줄은 새 결정이다.
    - 합의 에스컬레이션: 그 target 이 `WAITING_USER` 이고, key 가 그 에스컬레이션의 issue id 다.
  - 답 대기(`WAITING_USER`) 중 gap key 에 결속된 DEC 초안. 결속은 수용 함수의 ownership 검사(gap 기록 때 정본 대비 현재 gap key 의 DEC 추가·수정만)가 본다. 그 밖의 변경이 섞인 초안은 거부되고, 함께 붙인 새 결정은 결정만의 계획으로 멈춘다.
- 다른 key·kind 의 답 모양 줄, 대기 단계가 끝난 뒤의 줄은 대기 중이라도 새 결정 후보다.
- gap 이 대기 중일 때 그 gap 에 결속되지 않은 DEC 를 고친 초안은 기존 수용 검사가 거부한다(`CONTRACT_DRAFT_INVALID`, `OWNERSHIP_DOC_GAP`). 그런 변경이 필요하면 먼저 `--supersede-doc-gap <대상>` 으로 gap 을 닫고(사용자 승인) 다시 초안을 낸다.
- 정본·원장 ledger·체크포인트·요청·작업 트리는 그대로다.
- 계획은 기존 판정 함수로 계산한다. 담는 항목:
  - 재합의. 이 변경으로 무효가 되는 합의(`effects.reconsensus`)와 이 변경 전부터 이미 대기 중인 재합의(`effects.reconsensus_pending` — 예: 닫힌 DOC_GAP 이 남긴 impl 재합의)를 나눠 적는다. 둘 다 실제 다음 실행이 돌리는 합의이고, 예정 모델 호출에 그 합의의 호출이 들어간다. 디자이너 차례(`DESIGNER_PENDING`)에서 멈춘 합의는 첫 역할을 다음 실행이 정하므로 `consensus-<단계>(first role decided at next run)` 로 적는다.
  - 리뷰 재승인
  - 다시 도는 완료 unit 과 진행 중 unit
  - 첫 재실행 뒤의 완료 unit 사슬(`effects.unit_checkpoint_chain_stop`에 재실행 unit·뒤 완료 unit·정지 사유). 재실행이 여전히 필요하고 뒤 완료 기록이 남아 있으면 재합의 뒤 워커 호출 전에 `UNIT_CHECKPOINT_CHAIN_STALE` 로 멈춘다. 이는 적용 조치가 아니다. 계약 변경 승인은 원복·replay·비파괴 복구를 승인하거나 실행하지 않는다. 워커·리뷰어 예정 호출은 사슬 문제를 해소한 경우의 계획이다.
  - 영향을 증명할 수 없는 unit(`UNKNOWN`)
  - 변경 전부터 유효하지 않던 완료 unit
  - projection lock 재확정, native 요청 조치, 예정 모델 호출
  - 대기 중인 DOC_GAP 체크포인트를 닫는 조치(`SUPERSEDE_DOC_GAP`). 지문이 고정된 gap(`WORKER_PENDING`·`REVIEW_PENDING`)이나 답이 아닌 변경이 온 `WAITING_USER` gap 위의 변경을 승인하면 그 gap 은 밑바탕이 바뀌어 재개할 수 없다. 적용이 그 체크포인트(대상 문자열 — 피처:event_id:체크포인트 sha)를 SUPERSEDED 로 닫는다. 이 조치가 있는 계획의 재합의·예정 호출·조치 문구는 gap 을 닫은 **뒤**의 impl 상태로 계산한다(조치 문구의 '닫은 뒤 impl 합의'). 이 조치가 없는 계획을 적용한 뒤 gap 사유로 멈추면 계획 이후 체크포인트가 바뀐 것이다.
  - 토큰·시간은 `UNKNOWN` 으로 둔다.
- 오케스트레이터는 detail 의 계획 요약을 사용자에게 **그대로** 보이고 승인 여부를 묻는다. `--contract-impact` 로 다시 봐도 된다. 비용을 줄여 말하거나 '영향 없음'으로 바꾸지 않는다.
- 사용자가 승인한 경우:
  1. `printf '%s\n' <계획 ID 전체> > .claude/ALLOW_CONTRACT_CHANGE` 로 1회용 승인 플래그를 만든다. `pre_bash_guard.sh` 가 플래그와 계획 ID를 대조하고, `--runner-approval`을 포함한 명령에서는 러너가 잠금 안에서 같은 파일을 단 한 번 소모한다. 이전 훅이 먼저 소모하면 새 러너는 적용하지 않는다.
  2. 출력된 `bash <스킬>/scripts/feature-run.sh --feature <id> --runner-approval --contract-change-apply <계획 ID>` 를 실행한다.
  3. 적용 명령은 같은 계산을 다시 하고, ID 가 같을 때만 적용한다(모델 0회). 적용 전 멈춤·보관은 run-state 의 누적 재시도 횟수와 stage 힌트를 바꾸지 않는다. 실제 수용 경로와 프로젝트 preflight 로 초안을 수용하고 원장을 ledger 한다. 승인된 조치도 수행한다: 미전송 PREPARED 요청을 보존한 채 폐기하고, lock 을 보관한다.
  4. 적용 결과(`CONTRACT_CHANGE_APPLIED`)의 detail 은 `다음(지금 상태 기준): …` 줄로 끝난다. 적용 뒤 정본·체크포인트에서 옵션 없는 일반 실행이 시작할 단계와 첫 모델 역할이다(정할 수 없으면 다음 실행이 정한다고 쓴다). 그다음 옵션 없는 일반 실행이 기존 재합의·unit 재실행·리뷰 게이트로 진행한다. `UNKNOWN` unit 은 적용 뒤 기존 `UNIT_CONTRACT_IMPACT_REQUIRED` 확정을 따로 받는다.
  5. **문구만 바뀐 완료 unit.** 계획의 '바뀐 필드'와 `CONTRACT_CHANGE_APPLIED` detail 이 문구만(확정 가능)이라고 적은 재실행 unit 은 일반 실행 **전에** 사용자에게 바뀐 필드를 보이고 영향이 없는지 묻는다. 없다고 하면 `--contract-impact` 의 답 템플릿(target_fingerprint 포함)으로 `.agent-work/unit-contract-impact.json` 을 쓰고 그 unit 을 `unaffected_units` 에 넣는다. 그 unit 은 워커 없이 unit 검사·targeted test 를 다시 돌려 통과할 때만 완료를 유지한다. 답을 쓰지 않거나 재검증이 실패하면 종전대로 변경 계약을 받은 워커로 다시 돈다. 테스트 기대·fixture·targeted_test·changes·symbols·참조가 바뀐 unit 은 확정 대상이 아니다. 오케스트레이터가 사용자 대신 '영향 없음'을 적지 않는다.
- 사용자가 거절한 경우: 초안을 고치거나 `--contract-change-hold` 로 후보를 보관한다. 원장 기존 줄은 건드리지 않는다.
- 사용자에게 묻지 않고 플래그를 만들거나 적용 명령을 실행하지 않는다. 승인 플래그는 Claude Code 도구 경로의 경계일 뿐이다. 같은 OS 계정의 프로그램이 러너를 직접 실행하는 것까지 막는 보안 경계는 아니다.
- 러너 권위 파일(`.agent-work` 의 정본·`contract-state.json`·합의·gap·에스컬레이션 체크포인트·lock·projection·`run-state.json`·`units/`·`native-agent/`·`contract-change/`)은 Edit·Write·MultiEdit·NotebookEdit 로 고치지 못한다. `pre_bash_guard.sh` 가 그 도구들의 PreToolUse 에서도 돈다. 셸 리디렉션 같은 다른 경로의 변경은 러너가 수용 때 정본 sha·ledger prefix·체크포인트 지문으로 잡아 멈춘다(`CONTRACT_TAMPERED`·`DECISION_JOURNAL_TAMPERED`·`CHECKPOINT_MISSING`).

### `DESIGNER_CANDIDATE_APPROVAL_REQUIRED` — exit 2 `NEED_USER`

워커가 진입한 뒤의 재합의(보통 승인된 계약 변경을 적용한 뒤)에서 디자이너 candidate 가 지금 유효한 완료 unit·진행 중 워커 계약·실행 lock 을 새로 무효화한다. 러너는 candidate 를 수용하지 않았다. 정본·원장·완료 기록은 그대로다.

- 이미 무효인 unit(승인된 변경이 예고한 재실행)만 건드리는 candidate 는 이 사유 없이 그대로 수용된다.
- candidate 는 계약 초안(`contract-draft.toon`)으로 옮겨졌다. disposition 은 원장에 붙지 않고 `reviews/` 에 남는다. 이미 초안이 있으면 옮기지 않고, detail 이 그 사실을 적는다.
- 다음 옵션 없는 일반 실행은 그 초안의 계약 변경 계획(`CONTRACT_CHANGE_*`)으로 멈춘다(모델 0회). 아래 절차대로 계획을 사용자에게 그대로 보이고 승인받아 `--contract-change-apply` 로 적용한다.
- 사용자가 거절하면 `--contract-change-hold` 로 초안을 보관한다. 그 뒤 재실행은 같은 검증자 리뷰로 디자이너를 다시 부른다(유료).

### `CONTRACT_CHANGE_BLOCKED` — exit 2 `NEED_USER`

변경 후보를 지금 적용할 수 없다. 정본·원장·요청·작업 트리는 그대로이고 모델 호출은 0회다. 적용 명령도 거부된다. detail 의 `[차단]` 코드대로 처리한다.

- `NATIVE_REQUEST_ACTIVE`: native 요청이 `DISPATCHING`·`DISPATCHED`·`RESULT_READY` 다. 그 요청은 지금 계약으로 만들어졌으므로, 결과를 새 계약에 귀속하지 않는다.
  1. `--contract-change-hold` 로 후보를 `contract-change/held/<시각>/` 에 보관한다. 초안과 ledger 뒤 원장 줄이 함께 옮겨지고, ledger 앞부분은 그대로다.
  2. 일반 실행으로 결과를 처리한다. `DISPATCHING` 은 `references/native-agent.md` 의 기존 복구 절차를 따른다.
  3. 보관 결과(detail)가 보인 `--contract-change-restore <보관본>` 으로 되돌린다. 파일을 손으로 옮기거나 원장에 붙이지 않는다. 러너 락 안에서 보관 뒤 ledger·원장이 그대로이고 활성 초안·기준 sha 가 없을 때만 초안·기준 sha·원장 끝 줄을 함께 되돌린다. 2단계에서 새 결정을 기록했거나 새 초안을 만들었으면 아무것도 바꾸지 않고 거부한다. 그때는 보관본의 변경이 아직 필요한지 사용자와 확인하고, 필요하면 지금 초안·결정으로 새로 옮긴다(보관한 결정 ID 를 다시 매기지 않는다). 한 보관본은 한 번만 복원된다. 그 뒤 다시 계획한다.
  - 요청을 자동으로 버리거나 다시 보내지 않는다.
- `NATIVE_REQUEST_TREE_CHANGED`: 미전송 요청의 호출 전 tree 와 지금 작업 트리가 다르다. 기존 `discard` 와 같은 조건으로 폐기하지 않는다. 변경을 확인·정리한 뒤 다시 계획한다.
- `RECOVERY_ACTIVE`: 활성 사슬 복구(`.agent-work/recovery/active.json`)가 있다. 같은 피처의 일반 실행은 승인 기록을 대조해 복구를 이어 간다. 새 계약 변경은 복구가 끝난 뒤 계획한다. 마커를 지우거나 손편집하지 않는다.
- `SCOPE_EXTENSION_EVIDENCE_MISSING`: 원장의 DOC_GAP 범위 확장이 이미 lock 에 들어가 있는데, 그 근거가 gap 체크포인트에 없다. 아래 `CHECKPOINT_MISSING` 과 같게 처리한다.
- `SCOPE_EXTENSION_UNATTRIBUTED`: 후보 계약에서 적용된 DOC_GAP 범위 확장이 같은 unit·경로에 귀속되지 않는다(확장이 걸린 unit 의 id 변경·삭제). 그대로 두면 다음 gap 기록이 그 승인 전체를 승계하지 못해 같은 승인의 다른 완료 unit 확장 근거까지 잃는다. 확장이 걸린 unit 의 id 는 유지하고 범위만 바꾸는 초안으로 고친다. id 변경은 지원하지 않는다. lock 재확정으로 두 lock 이 보관된 뒤에도 같다. 워커 진입 뒤 디자이너 candidate 가 같은 변경을 하면 `DESIGNER_CANDIDATE_REJECTED` 로 멈추고(정본·원장 불변, 초안으로 넘기지 않는다) 재실행 때 디자이너가 이 진단을 받는다.
- `NATIVE_REQUEST_STATE_UNKNOWN`: 요청 state 를 판정할 수 없다. 요청 파일을 사용자와 확인한다.
- `FEATURE_FINISHED`: 피처가 이미 끝났다(run-state `DONE`·`USER_ACCEPTED_UNAPPROVED`). 끝난 피처를 재합의·재검증으로 되돌리는 재개 경로는 없으므로 이 피처에서는 계약을 바꾸지 않는다. 후보는 `--contract-change-hold` 로 보관하고, 변경은 `--new` 로 새 피처에서 한다.

### `CONTRACT_CHANGE_PLAN_STALE` / `CONTRACT_CHANGE_NOT_APPLICABLE` / `CONTRACT_CHANGE_PLAN_UNKNOWN` — exit 2 `NEED_USER`

`--contract-change-apply` 가 아무것도 바꾸지 않고 거부됐다.

- `CONTRACT_CHANGE_PLAN_STALE`: 다음 셋 중 하나다. 승인을 새 계획으로 옮기지 않는다. detail 의 새 계획을 사용자에게 다시 보이고 다시 승인받는다.
  - 승인 뒤 후보·원장·체크포인트·lock·요청 state·작업 트리·실제 Git index(staged 상태)·HEAD·검사 설정(`CONTRACT_PREFLIGHT_*`·검사 명령·정책 경로) 가운데 하나가 바뀌어, 다시 계산한 계획 ID 가 다르다. 로그·메모(`notes.md`)·시각·run-state 는 ID 에 들어가지 않는다.
  - ID 를 확인한 뒤 원장·초안·기준 sha 가 바뀌었다. 적용은 그것들을 `contract-change/txn-input/` 에 고정하고(초안은 옮긴다) 계획의 지문과 대조한 뒤 그 사본만 수용한다.
  - 보관된 계획 파일 내용이 그 ID 와 맞지 않는다.
  - 요청 폐기 직전 조건(호출 전 tree·`PREPARED`·pending 포인터가 그 요청의 고정 경로 `native-agent/requests/<요청 ID>.json` 을 가리키는 온전한 객체 하나)이 깨졌다. 같은 ID 의 다른 파일을 가리키거나 뒤에 쓰레기가 붙은 pending 은 따라가지 않는다.
- `CONTRACT_CHANGE_NOT_APPLICABLE`: 계획 판정이 승인 대상이 아니다.
  - `BLOCKED` 면 적용할 수 없다.
  - `NO_EFFECT`·`SAFE` 면 승인이 필요 없고, 일반 실행이 기존 경로로 수용한다.
- `CONTRACT_CHANGE_PLAN_UNKNOWN`: 그 ID 의 계획 파일이 없다. 일반 실행이나 `--contract-impact` 가 보인 ID 전체를 쓴다.

`--contract-impact --json` 의 판정: 후보가 없으면 `NO_CANDIDATE`(복구할 사슬이 있으면 `chain_recovery` 가 붙는다 — `UNIT_CHECKPOINT_CHAIN_STALE`), 거부되는 초안만 있으면 `DEFER`(`defer_reason` `DRAFT_REJECTED` — 일반 실행은 `CONTRACT_DRAFT_INVALID`), 거부되는 초안과 새 결정이 함께면 결정만의 계획에 `draft_rejected` 가 붙는다(계획 ID 는 게이트와 같다). 끝나지 않은 적용·보관·복원 기록이 있으면 `INTERRUPTED`(`reason` `CONTRACT_CHANGE_INTERRUPTED`, exit 2)다. 미리 보기는 그 중간 상태로 계획하지 않고 복구도 하지 않는다. 일반 실행이 G0 에서 기록대로 마저 한 뒤 다시 본다.

### `CONTRACT_CHANGE_INTERRUPTED` — exit 2 `NEED_USER`

적용 트랜잭션 기록(`.agent-work/contract-change/txn.json`)이나 보관 기록(`contract-change/hold.json`)·복원 기록(`contract-change/restore.json`)이 남아 있는데, 기록만으로 앞뒤를 정할 수 없다.

다음 실행은 보통 기록만으로 복구한다. 적용은 (정본 sha, ledger) 쌍으로 판정한다. 기록에는 적용 전 ledger(`ledger_before`)와 적용 뒤 ledger(`ledger_after`)가 있다. 정본이 그대로인 적용(내용이 같은 초안 + 새 결정)도 ledger 로 가린다.

- (적용 전 정본, 적용 전 ledger): 되돌린다. 보류한 요청을 `PREPARED` 로, 고정한 초안과 기준 sha 를 함께 제자리로 되돌리고(그 자리에 새 초안이 있으면 둘 다 입력 사본에 남긴다) 기록을 `aborted-*` 로 옮긴다.
- (후보 정본, 적용 뒤 ledger): 커밋됐다. 남은 단계를 한 번만 마저 한다(재확정 기록, lock 보관, 요청 `ABANDONED`, DOC_GAP 닫기, 계획·입력 사본 보관, `applied.jsonl`). lock 재확정 기록(`manifests-rebase.json`)은 트랜잭션에 고정한 적용 전 지문과 같은 온전한 객체 하나일 때만 그대로 둔다. 형식만 맞거나 뒤에 다른 내용이 붙었으면 그 값으로 다시 쓴다.
- (후보 정본, 적용 전 ledger): 정본만 바뀌었다. 고정한 원장 사본으로 ledger 를 마저 쓴다. 라이브 원장의 앞부분이 사본과 다르면 멈춘다.
- 보관: 원장이 기록 때 그대로면 원장에서 보관본의 원장 줄 사본을 다시 떠 기록의 지문과 대조한 뒤 잘라 낸다. 이미 잘렸으면 사본이 지문과 같을 때만 넘어가고, 사본이 없거나 다르면 멈춘다. 그다음 지문이 같은 초안·기준 sha 를 옮긴다.
- 복원: 보관본 복원(`--contract-change-restore`)이 중단됐으면 일반 실행도 계획 전에 기록대로 마저 한다(원장 덧붙임·초안·기준 sha 이동). 보관 뒤 생긴 변경이나 보관본 변조로 마저 할 수 없으면 멈춘다.
- 적용 기록의 단계가 `DONE` 이면 완료 기록까지 쓰고 마커 보관 이동만 남았다. 다음 실행이 같은 완료 대조를 다시 거친 뒤 마저 옮긴다. `applied.jsonl` 은 다시 쓰지 않는다 — 이 계획의 줄이 없으면 멈춘다.

적용 기록은 어느 단계보다 먼저 승인 계획(계획 ID 의 내용 그대로인 `plans/<ID>.json` 또는 `applied/<ID>/plan.json`)과 대조한다. 기록의 `request_id`·`doc_gap_target`·`relock` 은 계획의 요청 폐기·DOC_GAP 닫기·lock 재확정 조치와, 정본 지문·`draft`·`inputs` 는 계획의 결속과, `input_dir` 는 고정 입력 경로(`contract-change/txn-input`)와 같아야 하고, `request_path` 는 그 요청의 고정 경로여야 한다. 커밋된 lock 재확정이면 `manifests_before`·`relock_locks` 도 있어야 한다. 키가 없는 것과 명시적인 `null`(조치 없음)은 다르다. 하나라도 다르거나 승인 계획이 없으면 아무 단계도 하지 않고 이 사유로 멈춘다. 다른 필드를 detail 이 말하고, 기록을 승인 계획의 값으로 되돌리면 다음 실행이 마저 한다. 요청을 바꾸는 단계(보류·폐기·보류 해제)는 활성 pending 을 따라가지 않는다. 기록의 요청 경로를 쓰고, pending 이 그 요청·그 경로를 가리키는 온전한 객체일 때만(요청 락 밖과 안에서 모두) 바꾼다. 아니면 요청과 pending 을 그대로 두고 완료 대조가 멈춘다.

`--contract-change-apply` 는 아무것도 바꾸기 전에 적용 이력(`contract-change/applied.jsonl`)을 한 번 떠서 확정한다. 줄바꿈으로 끝나는 온전한 JSON 객체 줄의 모음이 아니거나 이 계획의 줄이 이미 있으면 적용을 시작하지 않고 이 사유로 멈춘다(정본·ledger·요청·초안·이력 불변). 앞선 적용의 끊긴 쓰기일 수 있으니 이력을 사용자와 확인한다. 이력을 읽지 못하면 환경 오류다. 적용 기록은 복구가 받는 형식(위 필드와 지문 형식)일 때만 설치한다.

네 트랜잭션 모두 순서가 같다. 완료 증거를 기록과 대조하고, 완료 기록을 남긴 뒤, 활성 기록(마커)을 치운다. 대조가 어긋나면 마커를 남기고 완료 기록을 쓰지 않은 채 이 사유로 멈춘다. detail 이 어긋난 파일·상태와 경로를 말한다.

기록의 지문 `MISSING` 은 대조를 건너뛰라는 뜻이 아니다. 그 경로에 파일이 없어야 한다는 뜻이다. 보관 때 없던 초안·기준 sha 가 생겼으면 완료가 아니다.

권위 기록은 온전한 JSON 객체 하나일 때만 읽는다. 트랜잭션·보관·복원 기록, 계획 사본, 체크포인트, native 요청과 pending, 완료 표시, `applied.jsonl` 의 각 줄이 여기에 든다. 뒤에 쓰레기가 붙었거나, 두 번째 값이 있거나, 쓰다 끊긴 줄이 있거나, 판정에 쓰는 필드의 형식이 다르면 완료가 아니다. 활성 기록(마커)이 그렇게 손상됐으면 기록만으로 앞뒤를 정할 수 없어 이 사유로 멈춘다.

기록을 바꾸는 쓰기는 임시 파일에 쓰고, 그 내용을 기대값과 대조한 뒤에만 교체한다. 기대값은 원장이면 기록의 지문, `applied.jsonl` 이면 적용 전 이력 그대로에 이 계획의 줄 하나를 더한 것, 계획 사본이면 계획 ID, 체크포인트 사본이면 승인 대상 지문이다. 읽기나 복사가 실패하면 있던 기록을 그대로 두고 오류로 끝난다. 다음 실행이 같은 단계를 다시 한다.

- **보관**: `hold.json` → `held/<시각>/hold.json`
  - 완료 대조: ledger 가 보관 때 그대로, 원장이 ledger 의 줄 그대로(보관한 후보 모양과 무관), 보관본의 원장 줄 사본·초안·기준 sha 가 기록 지문, 기록에 없는 보관본
    파일 없음, 활성 경로에 초안·기준 sha 가 없음(결정만 보관했어도 같다. 보관 때와 다르거나 보관 뒤 생긴 초안은 옮기지 않고 멈춘다). 초안 없이 기준 sha 만 있으면 보관을
    시작하지 않는다. 원장 줄 사본을 다시 뜨거나 원장을 자를 때는 임시 파일이 기록 지문과 같을 때만 바꾼다
- **복원**: `restore.json` → `held/<시각>/restored.json`
  - 완료 대조: ledger 가 보관 때 그대로, 원장이 보관 전 전체, 초안·기준 sha 가 보관 때 상태(보관 때 없었으면 지금도 없음)이고 보관본에서 빠짐. 원장은 붙인 결과가 보관 전
    전체 지문과 같을 때만 바꾼다. 완료 표시(`restored.json`)는 그 보관본 경로와 보관 기록 지문(`hold_sha256`)을 가진 객체다. 완료 표시만 있고 마커가 남았으면
    다시 대조하고, 표시가 온전하지 않으면 대조를 마친 뒤 다시 쓴다. 마커 없이 표시만 손상됐으면 복원했는지 확정할 수 없어 다시 붙이지 않는다
- **적용 완료**: `txn.json`(COMMITTED → 완료 기록 뒤 DONE) → `applied.jsonl` 줄 + `applied/<ID>/txn.json`
  - 완료 대조: 기록의 조치가 승인 계획과 같음(어느 단계보다 먼저), 승인 계획 사본이 계획 ID 의 JSON 객체 하나, 정본이 후보, ledger 가 `ledger_after`, 활성
    원장의 앞 줄이 `ledger_after` 지문, 수용 marker 없음, 요청이 이 계획의 `ABANDONED`(`superseded_by_plan`)이고 그 pending 이 보관됨,
    재확정 기록, 보관한 lock 지문과 활성 lock 없음, 입력 원장 사본 지문, DOC_GAP 체크포인트가 닫기 전 사본(`applied/<ID>/doc-gap-before.json`,
    승인 대상 지문)과 내용이 같고 이 계획의 사유로 닫힘, `applied.jsonl` 이 온전한 JSON 줄의 모음이고 적용 전 이력(기록의 `applied_before` 줄 수·지문)이
    바이트 그대로 앞에 있으며 그 뒤에 이 계획의 줄 하나만 있음(DONE 이면 그 줄이 이미 있어야 한다). 요청 종결은 기록에 고정한 요청 파일이 그 요청의 이 계획 `ABANDONED`
    이고 보관한 pending 이 그 요청 파일 경로를 가리킨다
- **되돌림**: `txn.json`(PREPARED) → `aborted-<ID>-<시각>.json`
  - 완료 대조: 기록의 조치가 승인 계획과 같음(어느 단계보다 먼저 — 보류한 요청을 놓치지 않는다), 정본이 적용 전, ledger 가 `ledger_before`, 활성 원장의 앞 줄이
    `ledger_before` 지문, 수용 marker 없음, 요청이 `PREPARED` 이고 pending 포인터가 그 요청 파일을 가리킴. 훅이 dispatch 를 시작한
    상태(`DISPATCHING`·`DISPATCHED`·`RESULT_READY`)는 이 계획이 보류하지 않았거나 보류를 푼 기록이 있고 포인터가 남았을 때만 받는다. 보류 그대로, 종결,
    알 수 없는 상태, 포인터 없는 진행 상태는 멈춘다. 고정한 초안과 기준 sha 가 한곳에 함께(제자리 또는 입력 사본). 활성 경로로는 고정 기록과 지문이 같은 초안·기준 sha 만
    옮긴다. 고정한 초안이 없었으면 아무것도 옮기지 않고, 입력 사본에도 없어야 한다

적용 기록이 위 세 쌍 어느 쪽도 아니면 기록의 `base_canonical_sha256`·`candidate_canonical_sha256`·`ledger_before`·`ledger_after` 와 지금 상태를 사용자와 대조하고, 둘 중 하나로 되돌린 뒤 재실행한다. 완료 대조로 멈췄으면 정본을 건드리지 않는다. detail 이 말하는 파일을 그 내용·상태로 그 경로에 되돌리면 다음 실행이 마저 한다. 자동 원복은 없다. 이전 형식(ledger 결속 없는 `version` 1) 기록도 자동으로 판정하지 않는다. `--contract-change-hold`·`--contract-change-restore` 가 시작한 뒤 멈추면 그 명령도 `[FAIL]` 이 아니라 이 사유로 끝난다(기록이 남는다).

승인된 lock 재확정 기록(`contract-change/applied/<계획 ID>/manifests-rebase.json`)이 비었거나 형식이 다를 때도 이 사유로 멈춘다. 이 기록은 범위 확장 사슬의 근거라 답 수리·워커 진입 전에 확인한다.

- 적용이 커밋된 뒤 기록을 쓰다 중단됐으면 다음 실행이 트랜잭션에 고정한 적용 전 지문(`manifests_before`)으로 다시 쓴다. 이 경우는 멈추지 않는다.
- 트랜잭션이 이미 보관됐거나 지문이 없어 확정할 수 없으면 추정값으로 채우지 않는다. `applied/<계획 ID>/txn.json` 의 `manifests_before` 와 기록을 사용자와 대조해 바로잡은 뒤 재실행한다.

### `CHECKPOINT_MISSING` — exit 2 `NEED_USER`

러너가 만든 체크포인트가 사라져 완료 작업이 기대는 증거가 끊겼다. 최초 실행으로 보지 않는다(모델 0회, 상태 불변). 경우는 둘이다:

- **적용된 범위 확장의 근거 유실.** 원장의 DOC_GAP 범위 확장 경로가 이미 lock 에 들어가 완료 unit 의 범위가 됐는데, gap 체크포인트에 그 근거가 없다.
  - 이대로 진행하면 실행 projection 에서 그 경로가 빠져 완료 unit 이 다시 실행된다.
  - 옮긴 체크포인트를 같은 경로로 되돌린 뒤 재실행한다.
- **impl 합의 체크포인트 없음.** 워커 진입 lock 이 있는데 `consensus-impl.json`·`user-escalation-resume-impl.json` 이 둘 다 없다. 옮긴 파일을 되돌린다.

확장이 없는 gap 체크포인트를 치우는 명시 재시작은 이 사유에 걸리지 않는다. 그 뒤 붙이는 결정·초안은 위 계약 변경 게이트를 지난다.

pending gap 을 파일 이동 없이 닫으려면 `--supersede-doc-gap <대상>` 을 쓴다. 이 명령은 SUPERSEDED 로 닫고 gap·적용된 확장 기록을 보존한다.

- 대상은 체크포인트 하나다: `<피처 id>:<gap event_id>:<doc-gap-resume.json sha256>`. `--contract-impact` 가 대기 중인 체크포인트의 대상과 명령을 보여 준다.
- 사용자 승인 뒤 그 대상 문자열을 `.claude/ALLOW_CONTRACT_CHANGE` 에 쓴다(1회용). 훅은 플래그와 명령의 대상이 같은지를, 러너는 대상이 지금 체크포인트와 같은지를 본다. 다른 피처·다른 gap 이벤트·승인 뒤 바뀐 체크포인트는 거부된다. 한 명령에 닫기를 두 번 넣어도 막힌다.
- 처리 중인 native 요청이 있으면 거부된다.

### `UNIT_TEST_COMMAND_INVALID` — exit 2 `NEED_USER`

unit 진입에서 targeted test 를 실행할 수 없다. 워커를 부르지 않았고 수정 한도도 차감하지 않았다(모델 0회). 두 경우다.
- `argv[0]`: worktree 안 경로인데 실행 가능한 일반 파일이 아니거나(앞 unit 이 만들기로 한 파일을 만들지 않은 경우 포함), PATH 에도 worktree 루트의 실행 파일에도 없다. PATH 에 없는 이름이 worktree 루트의 실행 파일이면 러너가 `./<이름>` 으로 실행한다. 같은 이름의 파일에 실행 권한이 없으면 detail 이 고칠 argv 를 알려 준다.
- 선택자: 계약 수용 때 프로젝트 계약 preflight 가 판정하지 못한(`UNKNOWN`) 이 unit 의 선택을 앞 unit 이 끝난 지금 다시 확인하니 틀렸다. 기록은 `contract-preflight/units/<id>/last.json` 이다.

명령을 설치하거나, 앞 unit 의 구현을 사용자와 확인하거나, 초안으로 계약의 `targeted_test` 를 고친 뒤 재실행한다

### `LEGACY_FEATURE_CONTRACT` — exit 2 `NEED_USER`

`.agent-work` 에 구 Markdown 계약 문서가 있고 계약 정본·초안이 없다 — 이 런타임은 구 피처를 이어 가지 않는다(자동 변환·승계·이행 도구 없음). 사용자에게 알리고, 이전 런타임으로 그 피처를 끝내거나 `--new` 로 산출물을 archive 한 뒤 `request.txt` + 초안으로 새로 시작한다. 구 PASS·승인·native 대기 요청·워커 세션은 승격되지 않는다

### `TEST_RETRIES_EXHAUSTED` / `APPROVAL_STALE_REPEATED` — exit 2 `NEED_USER`

로그(`reviews/verify-*.log`)와 상황을 정리해 사용자 보고 후 멈춘다

### `BASELINE_CHECK_FAILED` / `BASELINE_CHECK_INCONCLUSIVE` / `BASELINE_CHECK_BYPRODUCT` — exit 2 `NEED_USER`

`config.sh` 의 `BASELINE_CHECK` 가 0 이 아닐 때(기본 1) 난다. 워커가 코드를 바꾸기 전 tree 에서 TEST_CMD 와 LINT_CMD 를 `VERIFY_TIMEOUT_SEC` 합산 한도로 따로 돌렸다(TEST_CMD 가 실패해도 LINT_CMD 를 돌린다). 도는 시점은 둘이다 — 첫 유료 호출 전(design/impl 단계에서 시작하고 `worker-baseline.tree` 가 없을 때)과 워커 진입 때(`worker-baseline.tree` 를 처음 쓰기 직전, 재사용 없이 늘, PASS 뒤에만 기준선을 기록). 모델은 한 번도 부르지 않았고 작업 트리·index·설정을 바꾸지 않았다.
- `BASELINE_CHECK_FAILED` — 기준선에서 이미 실패한다. 상세가 실패한 명령과 명령별 상태·exit·로그를 든다. 진행하면 기존 실패가 구현 실패·수정 턴으로 섞인다. 러너는 범위를 넓히거나 되돌리거나 통과로 치지 않는다. 사용자에게 고를 길을 묻는다: ① 워커 전에 피처 worktree 에서 실패를 고친다(다음 실행이 새 tree 를 다시 검사하고 그 수정은 피처 diff 에 들어간다) ② 그 수정을 합의 전에 정상 계약 절차로 계약 범위에 넣는다 ③ 최종 verify 는 그대로 통과해야 함을 알고 `BASELINE_CHECK=0` 으로 끈다. 아무것도 바꾸지 않고 재실행하면 같은 이유로 다시 멈춘다.
- `BASELINE_CHECK_INCONCLUSIVE` — 검사를 끝까지 못 돌렸다(timeout·exit 124~127·신호·시작 못 함). 상세가 명령별 상태를 든다. 도구·의존성·설정 누락 같은 환경 문제다 — 피처 worktree 에는 gitignore 입력이 복사되지 않는다. 환경을 고친 뒤 재실행한다.
- `BASELINE_CHECK_BYPRODUCT` — 검사가 작업 트리(gitignore 안 된 생성물)나 git index 를 바꿨다. 되돌리지 않았다. 부산물을 gitignore 하거나 검사가 쓰지 않게 고친 뒤 작업 트리·index 를 정리하고 재실행한다.
기록은 `.agent-work/baseline-check.json`(version 5 — 단계, 명령별 상태·원인·exit, tree, index 지문, 환경 키(명령에 상속된 환경 변수의 sha256; 내부 재개 ID는 검사에도 넘기지 않음), ignored 입력 digest)과 `.agent-work/baseline-check/*.log` 다. 첫 유료 호출 전에는 tree·index·`TEST_CMD`·`LINT_CMD`·환경 키·ignored 입력 digest 가 모두 같은 PASS 기록이 있을 때만 다시 돌리지 않는다(digest 를 계산하지 못했거나 기록을 읽지 못하면 다시 돈다). FAIL·TIMEOUT·INCONCLUSIVE·BYPRODUCT 기록은 통과로 재사용하지 않는다. 설치된 도구 같은 worktree 밖 입력은 확인할 수 없어 워커 진입 때 늘 다시 돈다.

### `VERIFY_TIMEOUT` / `VERIFY_INCONCLUSIVE` — exit 2 `NEED_USER`

리뷰 승인 뒤 최종 verify(TEST_CMD 다음 그 성공 뒤 LINT_CMD)가 코드 위반이 아닌 이유로 끝났다. 러너는 두 명령을 한 프로세스 그룹에서 `VERIFY_TIMEOUT_SEC`(초, 기본 3600, 두 명령 합산) 한도로 돌린다. LINT_CMD 단계에서 일어났어도 같은 reason 이다.
- `VERIFY_TIMEOUT` — 한도를 넘겨 감시자가 그룹을 끝냈거나(원인 `watchdog`), 명령이 exit 124 로 끝났다(하위 실행기의 시간 초과 — 원인 `exit_124`).
- `VERIFY_INCONCLUSIVE` — 감시자 없이 exit 125(하위 실행기가 결과를 확정하지 못함 — 원인 `exit_125`), exit 126·127(명령을 실행하지 못함: 권한·미설치·경로 — 원인 `exit_126`/`exit_127`, worktree 에 의존성·ignored 입력이 없는지 먼저 본다) 또는 exit 129 이상(신호 종료·크래시 — 원인 `signal`)으로 끝났다. 일반 실패 코드라도 로그에 `config.sh` 의 `TEST_ENV_FAILURE_PATTERN` 이 있으면(외부에서 멈춘 빌드 데몬, Docker 없음 등) 원인 `environment(<일치한 문구>)` 로 여기에 온다.

워커·리뷰어를 부르지 않았고 수정 한도(`test_retries`)도 차감하지 않았다. review 로 돌아가지 않았고 DONE 도 아니다.
보고할 것: detail 의 로그 경로(`reviews/verify-*.log`)·한도·원인·종료 코드·그룹 정리 여부. 실행 기록은 `reviews/verify.history.jsonl` 의 `status`(`TIMEOUT`/`INCONCLUSIVE`)·`timeout_sec`·`cause`·`group_cleanup` 이다.
복구: 멈춘 원인(무한 대기·외부 의존·느린 테스트)을 확인한 뒤 같은 러너 명령으로 재실행한다. 승인 지문이 유효하면 모델 재호출 없이 verify 부터 다시 돈다(검사가 작업 트리를 바꿨으면 기존 게이트대로 재리뷰). 테스트가 정상적으로 오래 걸리는 것이면 `VERIFY_TIMEOUT_SEC` 를 늘린다(진행 중인 피처에서 바꿔도 재합의 없음).
`group_cleanup` 이 `left` 면 테스트 프로세스 그룹이 정리 뒤에도 남아 있다 — 사용자가 직접 확인한다. 결과를 PASS 로 바꾸거나 승인·완료 기록을 고쳐 넘기지 않는다.

### `FAST_CHECK_RETRIES_EXHAUSTED` — exit 2 `NEED_USER`

프로젝트 빠른 검사(`config.sh` 의 `FAST_CHECK_CMD`, 계약은 `references/pipeline-contracts.md` 의 "프로젝트 빠른 검사")가 규칙 위반(exit 1)을 보고했고, 워커 자동 수정 한도(`MAX_TEST_RETRIES`, 피처 누적 — 끝난 수정 턴만 센다) 뒤에도 위반이 남았다.
리뷰어는 호출되지 않았고(위반이 남은 코드는 리뷰로 가지 않는다) 승인도 없다. 추가 자동 수정은 없다.

- 진단: detail 의 `fast-check/check-NNNN.log`(검사 명령 출력 원본 — 규칙·파일·위치·내용), `fast-check/last.json`(명령·cwd·종료 코드·실행 시간·tree), `fast-check/history.jsonl`(이전 실행 전부), 워커 수정 결과 `check-fix-NN-result.json`.
- 사용자에게 진단을 그대로 보고한다. 복구는 사용자가 정한다: ① 위반을 feature-scope 범위 안에서 직접 고친다 ② 규칙이나 검사 명령이 틀렸으면 프로젝트의 검사 쪽을 고친다 ③ 규칙이 합의 문서·conventions 와 충돌하면 어느 쪽이 맞는지 정한다(문서를 바꾸면 기존 합의 규칙대로 재합의).
- 그 뒤 같은 명령으로 재실행하면 검사부터 다시 돈다 — 통과해야 리뷰로 가고, 여전히 위반이면 모델 호출 0회로 같은 사유로 멈춘다.
- 하지 않는 것: `run-state.json` 의 `fast_check_retries`·stage 수정, `fast-check/`·리뷰 체크포인트 삭제, 사용자 지시 없이 `FAST_CHECK_CMD` 를 비우기, 억제 주석으로 위반 숨기기.

워커 수정(`worker-check-fix.md`)이 낸 미결정은 이 reason 이 아니라 `UNDECIDED`, 범위 밖 수정은 `SCOPE_VIOLATION` 으로 온다(기존 절 그대로).
수정 턴이 도중에 중단됐거나 게이트에서 멈춘 뒤의 재실행은 러너가 `check-fix.pending.json` 으로 먼저 판정한다(모델·검사 호출 0회): 범위 밖 변경이 남아 있으면 다시 `SCOPE_VIOLATION`, 완료를 확인할 수 없는데 코드가 바뀌었으면 `WORKER_OUTCOME_UNCERTAIN` — 호출 전 tree(`check-fix-NN-before.tree`)로 되돌리거나 범위 밖 변경을 정리하는 것은 사용자가 한다. 그 턴이 미결정을 돌려줬는데 `doc-gap-resume.json` 이 남기 전에 중단됐으면 러너가 결과 JSON 에서 미결정을 다시 기록해 `UNDECIDED` 로 멈춘다(작업 트리가 그 턴의 호출 후 tree `check-fix-NN-after.tree` 와 다르면 기록하지 않고 `WORKER_OUTCOME_UNCERTAIN` — 그 tree 로 되돌린 뒤 재실행). 끝난 턴을 다시 확정해도 한도는 한 번만 센다. 사용자 결정 뒤 재실행은 검사 → 남은 한도 안의 수정 → 재검사 → 리뷰 순서다.

### `FAST_CHECK_ERROR` — exit 2 `NEED_USER`

프로젝트 빠른 검사를 끝까지 실행하지 못했다. 통과·생략·규칙 위반 어느 것도 아니다 — 리뷰어·수정자·워커를 부르지 않았고 자동 코드 수정도 없다(도구가 못 돈 것은 코드 수정으로 풀리지 않는다). detail 의 kind 로 원인을 구분한다.

- `COMMAND_NOT_RUNNABLE`(exit 126/127): 도구 누락·경로 오류·실행 권한 없음. 명령은 피처 worktree 루트에서 실행된다 — 상대 경로의 스크립트가 worktree 에 있는지(커밋됐는지) 확인.
- `TIMEOUT`: `FAST_CHECK_TIMEOUT_SEC`(기본 120초) 초과로 종료시켰다. 검사 범위를 줄이거나(`FAST_CHECK_CHANGED_FILES`) 제한을 조정.
- `UNEXPECTED_EXIT`: 0(정상)·1(위반) 이외의 종료 코드. `NO_DIAGNOSTICS`: exit 1 인데 출력이 비어 있어 고칠 대상을 알 수 없다. 둘 다 프로젝트 어댑터가 종료 코드 계약을 따르게 고친다.
- `INVALID_CONFIG`: `FAST_CHECK_TIMEOUT_SEC` 가 양의 정수가 아니다(명령은 실행되지 않았다).
- `WORKTREE_MODIFIED` / `INDEX_MODIFIED`: 검사가 읽기 전용 계약을 어기고 파일이나 git index 를 바꿨다(자동 수정·포매팅·`git add`). 변경은 **원복하지 않고 그대로** 있다 — `fast-check/last.json` 의 `modified_paths`·`out_of_scope_paths` 를 보고하고, 파일 변경을 되돌릴지 유지할지는 사용자가 정한다(자동 원복 금지). 명령에서 자동 수정을 뺀다. index 변경(`INDEX_MODIFIED`)은 index 가 검사 전 상태로 돌아오기 전에는 재실행이 검사 명령을 실행하지 않고 같은 사유로 다시 멈춘다 — 사용자 확인 뒤 직접 되돌린다.

원인을 고친 뒤 같은 명령으로 재실행하면 검사부터 다시 돈다(고치지 않은 재실행은 모델 호출 0회로 같은 사유). 검사가 바꾼 코드를 유지하면 그 코드는 재검사·재리뷰를 지난다 — 이전 승인은 지문이 달라 재사용되지 않는다. `FAST_CHECK_CMD` 를 비워 검사를 끄는 것은 사용자가 명시적으로 정할 때만 한다.

### `UNIT_CHECK_RETRIES_EXHAUSTED` / `UNIT_CHECK_ERROR` / `UNIT_CHECK_STALE_VIOLATION` — exit 2 `NEED_USER`

Unit 정적 검사(`config.sh` 의 `UNIT_CHECK_CMD`, 계약은 `references/pipeline-contracts.md` 의 "Unit 정적 검사 · 위험도별 추가 검증")에서 멈췄다. 세 경우 모두 그 unit 의 `done.json` 은 새로 확정되지 않았고 다음 unit·리뷰로 가지 않았다. detail 의 `units/<id>/unit-check/check-NNNN.log`(검사 출력 원본)와 `last.json` 을 사용자에게 보고한다.

- `UNIT_CHECK_RETRIES_EXHAUSTED`: 규칙 위반이 unit 수정 한도(`MAX_TEST_RETRIES`, targeted test 수정과 공유) 뒤에도 남았다(targeted test 는 통과). 추가 자동 수정은 없다. 사용자가 ① 위반을 unit scope 안에서 직접 고치거나 ② 규칙·검사 명령 쪽이 틀렸으면 프로젝트의 검사 설정을 고치거나 ③ 규칙이 합의 문서·conventions 와 충돌하면 어느 쪽이 맞는지 정한다. 그대로 재실행하면 모델 호출 0회로 같은 사유다. 검사 설정만 고쳤으면 검사부터, 코드를 직접 고쳤으면 기존 재개 규칙대로 그 unit 의 워커 턴부터 다시 돈다.
- `UNIT_CHECK_ERROR`: 검사를 끝까지 실행하지 못했다(통과·생략·위반 어느 것도 아니다 — 워커·테스트 호출 없음). kind 는 `FAST_CHECK_ERROR` 와 같다(`COMMAND_NOT_RUNNABLE`·`TIMEOUT`·`UNEXPECTED_EXIT`·`NO_DIAGNOSTICS`·`INVALID_CONFIG`·`WORKTREE_MODIFIED`·`INDEX_MODIFIED`). 원인을 고친 뒤 재실행하면 워커 재호출 없이 그 unit 의 검사부터 다시 돈다.
  `WORKTREE_MODIFIED` 는 검사가 파일을, `INDEX_MODIFIED` 는 git index 를 바꾼 것이다 — 변경은 원복되지 않고 남아 있으며, **검사가 만든 변경이 해소되기 전에 재실행하면 검사·모델 0회로 다시 멈춘다.** 해소 = 검사가 바꾼 경로(`last.json` 의 `modified_paths`)가 검사 전 내용(`tree_before`)으로 돌아오고 index 가 검사 전 상태로 돌아온 것이다. 다른 파일을 더 고치거나 검사 명령만 고치는 것은 해소가 아니다. 사용자 확인 뒤 그 경로·index 를 직접 되돌리고 명령에서 자동 수정·포매팅·`git add` 를 뺀다(자동 원복 금지 — detail 에 아직 남은 경로가 적힌다).
- `UNIT_CHECK_STALE_VIOLATION`: 이미 완료된 unit 이 **지금의 코드·지금의** `UNIT_CHECK_CMD` 로는 위반이다 — 완료 당시의 PASS 는 지금 상태에 대한 것이 아니다(detail 의 '재검증 사유': 완료 뒤 검사를 새로 켰거나 명령을 바꿈 / 검사 뒤 그 unit 의 코드가 바뀜 — 뒤 unit·수정자·worker-fix·수동 수정 / 검사 스크립트·규칙(`UNIT_CHECK_POLICY_PATHS` 로 선언한 경로 포함)이 바뀜). 수정자가 만든 위반이면 다음 리뷰어를 부르기 전에 멈춘 것이다. review·verify 진입에서 났으면 리뷰어·`TEST_CMD` 는 호출되지 않았다. 완료 체크포인트·뒤 unit 은 그대로이고 워커를 다시 부르지 않았다. 사용자가 ① 위반을 unit scope 안에서 직접 고치거나(재실행은 검사부터 — 통과하면 다음 단계로 가고 고친 코드는 전체 review 를 지난다) ② 설정·검사 스크립트 변경이 의도가 아니면 되돌린다.

하지 않는 것: `units/<id>/unit-check/`·`done.json`·`run-state.json` 을 지우거나 고쳐서 넘기기, 사용자 지시 없이 `UNIT_CHECK_CMD` 를 비우기, 억제 주석으로 위반 숨기기. 수정 턴이 낸 미결정은 `UNDECIDED`, unit scope 밖 수정은 `UNIT_SCOPE_VIOLATION` 으로 온다(기존 절 그대로).

### `RISK_VERIFY_RETRIES_EXHAUSTED` / `RISK_VERIFY_ERROR` / `RISK_VERIFY_NEEDS_USER` — exit 2 `NEED_USER`

리뷰 승인 뒤의 위험도별 추가 검증(`config.sh` 의 `RISK_VERIFY_CMD`)에서 멈췄다. 세 경우 모두 `TEST_CMD` 는 실행되지 않았고 `DONE` 이 아니다. detail 의 `risk-verify/check-NNNN.log`·`last.json`(`risk_level`·`checks`·`reasons`)을 사용자에게 보고한다.

- `RISK_VERIFY_RETRIES_EXHAUSTED`: 검증 위반이 워커 수정 한도(`MAX_TEST_RETRIES`, 최종 테스트 수정과 공유) 뒤에도 남았다. 사용자가 범위 안에서 직접 고치면(고친 코드는 재리뷰 → 재검증을 지난다) 또는 검증 명령 쪽을 고치면 같은 명령으로 재실행한다. 그대로 재실행하면 검증 1회·모델 0회로 같은 사유다.
- `RISK_VERIFY_ERROR`: 검증을 끝까지 실행하지 못했다 — 워커를 부르지 않았고 한도도 쓰지 않았다. kind 는 `FAST_CHECK_ERROR` 의 것에 `RESULT_INVALID`(exit 0 인데 `$RISK_VERIFY_RESULT` 결과 JSON 이 없거나 형식이 틀림 — `checks`·`reasons` 항목 형식 포함. 위험도를 LOW 로 가정하지 않는다)와 `RESULT_INCONSISTENT`(exit 0 인데 `checks` 에 `FAIL` 이 있음 — 통과도 코드 위반도 아니다: 실패한 검증이 있으면 exit 1 + 진단을 내도록 검증 명령을 고친다. 워커에게 코드를 고치게 하지 않는다)가 더해진다. 프로젝트 어댑터·환경을 고친 뒤 재실행. 검증이 소스를 바꿨으면(`WORKTREE_MODIFIED`) 되돌릴지는 사용자가 정하고, 범위 안 변경이 남으면 재리뷰를 지난다. 검증이 git index 를 바꿨으면(`INDEX_MODIFIED`) **index 를 검증 전 상태로 되돌리기 전의 재실행은 검증 명령·모델 0회로 다시 멈춘다** — 사용자 확인 뒤 직접 되돌린다(자동 복구 금지).
- `RISK_VERIFY_NEEDS_USER`: 검증 명령이 위험도를 판정하지 못했거나(`RISK_UNKNOWN`) 사람의 확인을 요구했다(`HUMAN_REVIEW_REQUIRED`). **위험도를 추측하거나 LOW 로 간주해 진행하지 않는다.** 판정 근거(`reasons`)와 실행한 검증(`checks`)을 그대로 보고하고 사용자 결정을 받는다 — 분류 규칙을 프로젝트 검증 명령에 추가하거나, 프로젝트가 정한 확인 절차를 사용자가 수행한 뒤 재실행한다.

하지 않는 것: 사용자 지시 없이 `RISK_VERIFY_CMD` 를 비우기, 결과 JSON·`risk-verify/` 기록·`run-state.json` 을 고쳐서 넘기기, 검증 명령·규칙을 워커에게 고치게 하기.

### `REVIEW_OUTPUT_INVALID` — exit 2 `NEED_USER`

리뷰어가 JSON 을 돌려줬지만 출력 계약(스키마 → 버전 → origin/`fix_ref` → DOC_GAP `code_refs` 경로 → verdict 일관성)에 어긋남. 승인도 수정 요청도 아니며 수정자는 호출되지 않았다. 원본 결과·이벤트 로그·invocation id·입력 지문·구조화 진단(`issue_id`/`field`/`observed`/`expected`/`rule_id`)이 `reviews/invalid-review.json` 에 남는다.
**그대로 재실행해도 리뷰어는 호출되지 않고 같은 진단이 나온다**(같은 프롬프트를 같은 세션에 재전송하지 않는다 — codex resume marker·미수용 세션을 지우거나 우회하지 않는다). detail 의 위반 목록을 사용자에게 보고하고, ① 검사기(impl-review-loop) 버그였으면 고치고 `scripts/lib/runtime.sh` 의 `REVIEW_CHECKER_VERSION` 을 올린 뒤 같은 명령으로 재실행(입력이 같으면 저장된 출력을 로컬 재검증
— 모델 0회. 입력에는 작업 트리·범위·직전 리뷰뿐 아니라 계약 문서 request/design/implementation/approach/decisions 의 내용도 들어간다 — 코드가 그대로여도 계약 문서가 바뀌었으면 재사용되지 않고 detail 이 달라진 문서를 알려 준다) ② 새 리뷰가 필요하면 사용자 승인 뒤 `--new-review-attempt` 를 붙여 재실행(새 attempt Round 1·새 세션, `--new` 아님).
`fix_ref` 를 추정으로 고쳐 넣지 않는다. 검사는 스키마 파일 전체(required·enum·minItems·minLength·정의되지 않은 필드)를 먼저 보고(`SCHEMA_INVALID`, 위반 필드마다 따로), 통과한 출력에만 조건부 필드 규칙을 적용한다

### `UNIT_CONTRACT_IMPACT_REQUIRED` — exit 2 `NEED_USER`

unit 계약의 영향 여부를 러너가 정할 수 없음(모델 0회): ① 완료된 unit 인데 전역 입력(conventions.md·어느 레코드도 참조하지 않는 사용자 결정·계약 버전 묶음 — closure 의 `global.json`)만 바뀜 ② 계약 스냅샷이 없는 과거 산출물.
문구 필드만 바뀐 완료 unit 은 이 확정의 선택 대상이다(`unit-contract-impact.request.json` 의 `optional_units` — 넣지 않아도 멈추지 않는다. 위 `CONTRACT_CHANGE_APPROVAL_REQUIRED` 의 5).
①② 는 detail 의 대상 unit 을 사용자와 확인해 `.agent-work/unit-contract-impact.json` 에 `{"version":2,"target_fingerprint":"<detail·unit-contract-impact.request.json 의 값 그대로>","affected_units":[…],"unaffected_units":[…]}`(대상을 빠짐없이 한쪽에만)로 확정하고 재실행.
`target_fingerprint` 는 사용자가 본 계약(대상 unit 의 closure·전역 입력)의 지문이다 — 확정한 뒤 계약이 또 바뀌면(합의 단계의 디자이너 수정 포함) 같은 파일은 적용되지 않고 모델 0회로 다시 멈추므로, 새 diff 를 사용자에게 다시 보여 주고 새 지문으로 다시 확정한다(값만 바꿔 끼우지 않는다).
지문 없는 version 1 은 거부된다 — `unaffected` 는 완료 체크포인트 유지, `affected` 는 그 unit 이 변경 계약으로 다시 돈다. 오케스트레이터가 임의로 '영향 없음'을 적지 않는다(각 unit 의 `global-impact.diff` 를 사용자에게 보여 준다)
특정 unit 에만 영향을 주는 impl 결정은 사용자 확인 뒤 그 unit 레코드의 `user_decision_refs` 로 참조하면 전역 입력이 되지 않아 이 확정을 부르지 않는다

### `UNIT_CONTRACT_STALE` — exit 2 `NEED_USER`

unit 완료 확정 직전 또는 review/verify/DONE 진입 직전에, 완료 체크포인트가 현재 계약(그 unit 의 closure — unit 레코드·참조 레코드·결속 사용자 결정, 그리고 전역 입력)에 대해 유효하지 않음이 드러남(같은 실행 도중 정본·원장이 바뀐 경우). 이전 완료·승인은 재사용되지 않았다. 같은 명령으로 재실행하면 합의 상태를 다시 확인한 뒤 첫 stale unit 부터 `[CHANGED CONTRACT]` 를 받은 워커 턴 → targeted test 로 새 `done.json` 을 만든다

**실행 중 계약 수정(예방과 복구)** — unit 계약 지문은 그 unit closure 의 canonical 레코드를 해시한다. 의미가 같은 문장 손질·메모 추가도 그 레코드를 가진 unit 을 stale 로 만들고, 뒤 unit 이 이미 완료돼 있으면 `UNIT_CHECKPOINT_CHAIN_STALE` 로 이어진다(의미 동등성은 판정하지 않는다 — 의도된 안전장치다). TOON 표현·key 순서만 바뀐 초안은 canonical 이 같아 영향이 없다.

- 측정 결과·관찰·진행 메모: **계약 밖**의 별도 파일(`.agent-work/notes.md` — 어떤 지문에도 들어가지 않는다)에 적는다. 어느 unit 도 참조하지 않는 레코드에 적어도 unit 은 유지되지만, 합의 PASS 지문은 단계 계약 절 전체를 해시하므로 그 단계 검증자 재합의(유료 호출)가 돈다.
- 고치기 전·고친 뒤 재실행 전: `feature-run.sh --feature <id> --contract-impact` 로 확인한다(모델·검사 명령 0회, run-state·체크포인트·합의 지문 불변 — 파일 시스템 전체가 불변인 것은 아니다: 계약 렌더링 파생물 `.agent-work/.unit-contract/` 를 갱신하고 `live.log` 에 출력을 덧붙이며 실행 동안 러너 락을 잡는다). 지금 정본·원장 상태로 재실행하면 어느 합의가 무효가 되고 어느 unit 이 다시 실행되는지(바뀐 레코드·되돌릴 원래 값·뒤 unit 사슬), 진행된 unit 의 closure 라 고치면 안 되는 레코드가 무엇인지 출력한다. 러너의 판정을 그대로 보여 줄 뿐 의미가 같은 변경인지는 판단하지 않는다. 기존 worktree 를 찾아 검증만 한다 — 부트스트랩하지 않고 누락된 안전 게이트 설정(`.codex`·`.claude/settings.json`·`.claude/hooks`)도 복사하지 않으며(`[주의]` 로 보고만), 실패해도 run-state 를 쓰지 않는다. run-state 가 이미 `DONE` 이면 일반 재실행은 합의·unit 을 다시 보지 않고 즉시 끝나므로, 출력의 `[DONE]` 줄대로 위 판정은 재실행 결과가 아니라 **문서 변경의 잠재적 영향**이다 — DONE 뒤 계약 변경은 재실행으로 구현에 반영되지 않는다(되돌리거나, 반영이 필요하면 사용자에게 알려 결정을 받는다).
- 미수용 초안(`contract-draft.toon`)이 있으면 다음 일반 실행은 그 초안부터 수용한다. 출력은 정본 기준(`[초안 있음]` 표시)과 끝의 "■■ 미수용 초안 기준" 을 나눈다. 초안 기준은 실제 수용과 같은 함수·같은 입력(base·기준선 tree·DOC_GAP base·gap key·소유권)으로 임시 사본에서 계산한다 — 수용 거부면 그 사유(다음 실행의 `CONTRACT_DRAFT_INVALID` 와 같다)를, 수용되면 그 뒤의 합의·unit 판정을 보인다. 정본·초안·state·원장·거부 진단 파일은 바꾸지 않는다. 초안을 미리 검사하는 정식 경로가 이것이다.
- 참조 레코드를 실수로 고쳤다: `--contract-draft` 초안에서 레코드를 원래 값으로 되돌려 수용하고 재실행 — 지문이 다시 맞아 완료 체크포인트가 그대로 쓰인다(워커 0회). 원래 값은 `units/<id>/contract/baseline/local.json`(전역 입력은 `global.json`)에 있다.
- 구현 계약을 실제로 바꿔야 한다: 그 unit 과 뒤의 완료 unit 이 다시 실행된다. 워커 진입 뒤에는 러너가 초안·새 결정을 수용 전에 계획으로 멈춘다(`CONTRACT_CHANGE_APPROVAL_REQUIRED`·`CONTRACT_CHANGE_UNKNOWN`) — 오케스트레이터가 미리 보기를 건너뛰어도 그렇다. 계획을 사용자에게 보이고 승인받은 뒤 `--contract-change-apply` 로 적용한다(`--contract-impact --json` 은 같은 계획을 기계 판독용으로 낸다).
- 영향을 판단할 수 없다: 임의로 '영향 없음'으로 두지 않는다 — 재실행 비용을 알리고 사용자가 정한다.

계약 변경을 유지할 때만 뒤 unit 재실행이 필요하다. 자동으로 뒤 unit 을 다시 돌리거나 모델에게 변경의 무해성을 판정시키지 않는다.

### `FOREIGN_WORKTREE_CHANGE` — exit 2 `NEED_USER`

리뷰어가 `OUT_OF_SCOPE_CHANGE` 를 냄. **자동 원복하지 않는다** — 같은 working tree 의 다른 세션 변경일 수 있다. `state.json.review` 의 해당 이슈 파일 목록을 사용자에게 보여 주고, 사용자가 "워커 과잉 변경이라 되돌린다 / 다른 작업이라 보존하고 범위를 넓힌다" 를 결정한다.
파이프라인은 어느 쪽도 스스로 하지 않는다

### `SCOPE_VIOLATION` — exit 2 `NEED_USER`

워커·수정자 호출 전후 write-set 이 `feature-scope.json`(정본 implementation 의 changes 에서 만든 projection) 범위를 벗어남(`state.json.files`). 위와 같이 사용자 결정. 자동 원복 금지

### `SCOPE_MANIFEST_CHANGED` — exit 2 `NEED_USER`

`feature-scope.json`(projection)이 워커 진입 시 확정한 `feature-scope.lock.json` 과 다르거나 정본에서 다시 만든 projection 과 다르거나, 워커·수정자 호출 중 둘 중 하나가 바뀜(범위를 넓혀 검사를 우회하는 경로). 자동 복구 없음. projection 은 손으로 고치지 않는다 — 의도한 범위 변경이면 초안으로 정본의 changes 를 고쳐 수용한 뒤 사용자가 lock 을 치우고 재실행(impl 재합의 → 새 projection·lock), 아니면 원본을 lock 과 같게 되돌린다

### `SCOPE_BASELINE_CHANGED` — exit 2 `NEED_USER`

워커·수정자 호출 중 `worker-baseline.tree` 가 바뀜. 이 파일은 `new_file_roots` 아래 소유권 판정의 기준이라 바꾸면 기존 파일 보호가 풀린다(빈 tree 로 바꾸는 우회). 러너·루프는 호출 전에 읽은 값으로 판정하고 파일 변경은 자동 복구 없이 중단하며, 기대값을 `worker-baseline.guard.json` 에 남긴다(index·manifest 검사보다 먼저 기록하므로 다른 사유로 먼저 종료해도 가드는 남는다).
복구 전 재실행은 stage 와 무관하게 러너 진입 시 전역 검사에서 모델·테스트 호출 0회로 같은 사유로 다시 멈춘다(변조된 값을 새 기준선으로 읽는 우회, verify 의 worker-fix 중단 뒤 verify 재진입으로 DONE 이 되는 우회 차단). 사용자가 원래 값(`expected`)으로 되돌리고 워커·수정자 변경을 확인한 뒤 재실행

### `UNITS_MANIFEST_CHANGED` — exit 2 `NEED_USER`

`implementation-units.json`(projection)이 워커 진입 시 확정한 `implementation-units.lock.json` 과 다르거나 정본에서 다시 만든 projection 과 다르거나 unit 워커 호출 중 바뀜. 자동 복구 없음. 의도한 분할 변경이면 초안으로 정본의 `units` 절을 고쳐 수용한 뒤 사용자가 lock 을 치우고 재실행(impl 재합의 → 새 lock, closure 가 그대로인 unit 의 완료 체크포인트는 유지), 아니면 원본을 lock 과 같게 되돌린다

### `UNIT_HANDOFF_PENDING` — exit 2 `NEED_USER`

후속 unit으로 넘긴 동작의 현재 완료 증거가 없거나 서로 맞지 않는다. 러너는 코드와 기존 결과를 보존하고, 미확인 unit의 `done.json` 작성 또는 전체 리뷰 진입을 막는다.

- detail에 나온 source/receiver unit과 정본의 DES·IMP 소유자, `handoffs`·`incoming_handoffs`·`completed_handoffs`, 실제 targeted test 결과를 대조한다. key와 DONE 기록을 손으로 만들어 통과시키거나 기존 기록을 삭제하지 않는다.
- 담당 IMP나 검증 경로가 정본에 없다면 DOC_GAP을 기존 계약 변경 절차로 해결한다. 승인된 범위 밖의 새 담당이나 구현을 인계 메모만으로 추가하지 않는다.
- 이미 구현 확인을 받은 동일 인계에서 선행 구현만 바뀌었다면 승인된 사슬 복구의 실제 targeted 재검증으로 증거를 갱신할 수 있다. 새 인계·바뀐 인계·누락된 구현 확인은 수신 워커의 구현 턴이 필요하다. 기존 복구의 승인·비용 범위와 재실행 안내를 따른다.
- 수신 구현과 현재 계약에 결속된 검사·인계 증거가 갖춰진 뒤 같은 명령으로 재개한다. 아무것도 고치지 않은 반복 실행은 완료 근거를 만들지 않는다. 구조 검사와 코드·동작의 의미 검토는 별개다(`pipeline-contracts.md`의 후속 구현 인계).

### `UNIT_SCOPE_VIOLATION` — exit 2 `NEED_USER`

unit 워커가 전체 범위 안이지만 현재 unit 의 scope 밖 경로를 바꿈(`detail` 에 경로). 원복하지 않고 멈춘다 — 과잉 구현이라 되돌릴지, 분할이 잘못돼 정본의 `units`·changes 를 초안으로 고칠지(impl 재합의) 사용자가 정한다. 다음 unit 으로 가지 않는다

### `UNIT_CHECKPOINT_CHAIN_STALE` — exit 2 `NEED_USER`

앞 unit 을 다시 실행해야 하는데 옛 결과 위에 완성한 뒤 unit 이 남았거나, 활성 복구가 스스로 진행할 수 없는 상태다. 자동 원복·replay 없음. 완료 기록을 옮기거나 삭제하지 않는다. 오래된 계약 변경 승인만으로는 복구를 시작하지 않는다.

먼저 읽기 전용 조회로 상태를 본다. 권위 기록·승인을 바꾸지 않고 모델을 부르지 않는다. 아래에서 "일반 실행"은 같은 명령에서 `--contract-impact --json` 을 뺀 것이다.

```bash
bash <skill_dir>/scripts/feature-run.sh --feature <id> --contract-impact --json
```

`chain_recovery` 의 `state`(상태)·`verdict`(판정 기록 또는 null)·`next_action`·`next_command`(실행할 명령 또는 null)·`condition`(먼저 채울 조건)을 그대로 따른다. 정지 결과(`last-result.json` 의 `recovery`, 로그의 `사슬 복구 판정`)도 같은 형식의 판정을 싣는다.

**처음 복구할 때.**

1. 의도한 계약이 이미 적용된 상태에서 `chain_recovery` 의 `plan_id`·`plan` 또는 일반 실행이 출력한 사슬 복구 계획을 그대로 제시한다. `preserve` 는 완료 유지, `rerun` 은 재실행, `revalidate` 는 완료를 유지할 수 있는지 기존 검사로 확인(근거 부족·확정 실패 시 재실행), `resume` 은 진행 중이던 시도를 보관하고 다시 시작, `continue` 는 아직 시작하지 않은 unit 의 첫 시도다.
2. 사용자에게 코드·index·증거 보존, 위 조건부 호출, 다른 요청과 충돌 시 정지를 설명한 뒤 **그 복구 계획 ID**에 동의받는다. 원본 체크아웃의 `.claude/ALLOW_CHAIN_RECOVERY` 에 64자리 ID 한 줄만 적고 일반 실행한다. 상태가 달라졌거나, 다른 ID거나, native 요청·DOC_GAP 이 아직 확인되지 않았으면 효과가 없다.
3. 승인 기록과 이전 작업은 `.agent-work/recovery/approved/<id>/` 에 남는다. 현재 소스 위에서 새 시도를 분리한다. 후속 완료 기록은 새 근거로 재검증되기 전에는 완료로 소비하지 않는다. 복구가 끝나도 기존 리뷰와 최종 TEST/LINT 를 그대로 거친다.

**판정(`verdict`)과 다음 행동.** `test_executed` 가 false 면 테스트가 실패한 것이 아니라 검사를 시작하지 않은 것이다. `evidence` 는 확인할 기록의 경로다.

- `REUSE_ELIGIBLE` — 재사용 후보. 완료 근거가 아니다. 다음 행동: 러너가 검사를 이어 간다. 모델 호출: 없음
- `REVALIDATED_PASS` — 현재 tree 와 입력에서 검사를 통과해 완료를 유지한다. 다음 행동: 러너가 이어 간다. 모델 호출: 없음
- `RERUN_REQUIRED` — 재사용할 수 없음이 확정됐다. 다음 행동: 권한이 있는 unit 은 새 승인 없이 재실행한다. 모델 호출: 승인한 한도 안
- `RETRY_CHECK` — 검사나 조회가 답을 내지 못했다. 다음 행동: 원인을 없애고 일반 실행. 새 승인·취소가 필요 없다. 모델 호출: 없음
- `REPLAN_REQUIRED` — 이 계획의 권한으로는 계속할 수 없다. 다음 행동: 아래 "후속 계획과 해제". 모델 호출: 승인 전 없음
- `BLOCKED_UNSAFE` — 기록·소스·입력이 승인하거나 검증한 것과 다르다. 다음 행동: `evidence` 의 것을 그 상태로 복원한 뒤 일반 실행. 모델 호출: 없음

- `RERUN_REQUIRED` 의 `reason`: `LINEAGE_UNPROVEN`(승인 전 변경의 수용 기록이 없거나 이어지지 않음), `RESULT_REMOVED`(뒤 unit 이 결과를 없앰), `DEPENDENCY_CHANGED`·`CONTEXT_CHANGED`, `DONE_INVALID`, `NOOP_TEST`, `UNIT_CHECK_FAILED`, `TARGETED_TEST_FAILED`. 재실행 워커는 같은 파일을 고친 뒤 unit 목록을 `[RECOVERY LATER CHANGES]` 로 받고, 뒤 unit 의 코드는 그대로 남는다.
- `RETRY_CHECK` 의 `reason`: 시간 초과·판정 불가(`test_result` 가 `TIMEOUT`·`INCONCLUSIVE`), `TEST_EXEC_ERROR`, `UNIT_CHECK_ERROR`, `GIT_EXEC_ERROR`, `RECORD_FAILED`, `UNRECORDED_OUTCOME`. 마지막 것은 검사 도중 끊겨 결과가 없는 경우다. 한 번의 일반 실행이 그 예약을 보관하고 멈추며, 한 번 더 실행하면 검사부터 다시 한다.
- `BLOCKED_UNSAFE` 는 유실된 git 객체(`EVIDENCE_OBJECT_MISSING`), 봉인·영수증·승인·잠금의 불일치, 링크로 바뀐 기록(`RECORD_SYMLINKED`), 승인 뒤 설명되지 않는 소스·index 변경, 처리되지 않은 요청, 불확실한 워커 결과다. `RERUN_REQUIRED` 로 낮추거나 새 호출로 대신하지 않는다.

**상태 전이.** 모든 명령은 조회나 일반 실행이다. 아래 승인 파일은 원본 체크아웃의 `.claude/` 아래에 두고, 사용자 승인 뒤 ID 한 줄만 적는다.

- 계획 미리 보기(활성 세대 없음) — 할 일: `ALLOW_CHAIN_RECOVERY` 에 `plan_id` → 일반 실행. 기록: `approved/<id>/` 봉인, `active.json`. 다음 상태: `ACTIVE`
- `ACTIVE` — 할 일: 일반 실행(끊겼을 때도 같다). 기록: unit 마다 판정·영수증, `progress.json`. 다음 상태: `ACTIVE`, 끝나면 `finished` → 리뷰
- `WAITING_USER`에서는 안내된 `--apply-decision`으로 현재 질문의 답을 반영한다. 승인된 계약에 결속되면 `ACTIVE`로 돌아간다.
- `STALE` — 할 일: `condition` 대로 복원·원인 해소 → 일반 실행. 기록: 판정. 다음 상태: `ACTIVE`
- `CANCELLED` — 할 일: `ALLOW_CHAIN_RECOVERY` 에 `resume_approval_id` → 일반 실행. 소스·index 가 취소 때와 같아야 한다. 기록: `resumed-<id>` 기록. 다음 상태: `ACTIVE`(같은 계획)
- `REPLAN_REQUIRED` — 할 일: `ALLOW_CHAIN_RECOVERY_REPLAN` 에 `replan.id` 나 `release.id` → 일반 실행. 기록: 교체 저널, `superseded.json`. 다음 상태: `ACTIVE`(후속) 또는 `RELEASED`
- `SUPERSEDING` — 할 일: 일반 실행. 새 승인이 필요 없다. 기록: 같은 저널의 남은 단계. 다음 상태: 위와 같음
- `RELEASED` — 할 일: 계약 변경 절차 → 새 `plan_id` 승인. 기록: `obligations/` 의 재검증 의무. 다음 상태: `ACTIVE`

활성 기록 자체를 검증하지 못하면 `status` 가 `INDETERMINATE` 다. `verdict` 가 가리키는 기록을 활성화 때의 상태로 복원하기 전에는 명령을 제시하지 않는다.

**후속 계획과 해제.** `REPLAN_REQUIRED` 는 `preserve` unit 이 마지막 검사에서 실패했거나, 한 번뿐인 마지막 수리까지 실패했거나, 승인한 워커 턴을 다 쓴 경우다. 승인 없이 일반 실행하면 모델을 부르지 않고 같은 판정으로 멈춘다.

1. 조회가 두 계획을 함께 보인다. `replan` 은 복구를 잇는 후속 세대, `release` 는 계약을 바꾸려고 세대를 닫는 것이다. 계약이 문제가 아니면 `release` 를 권하지 않는다.
2. 고른 계획의 unit 별 `effect`(`keep-completion`·`recheck`·`call-worker`)·`reason`·`used`(이미 쓴 시도)와 `max_worker_turns`(비용 상한)를 사용자에게 보이고 승인받는다.
3. 원본의 `.claude/ALLOW_CHAIN_RECOVERY_REPLAN` 에 그 `id` 한 줄을 쓰고 일반 실행한다. 조회는 승인을 소비하지 않는다. 그 사이 소스·index·계약·기록이 바뀌었으면 ID 가 달라져 효과가 없다. 다시 조회해 승인받는다.
4. 교체 도중 끊기면 일반 실행이 같은 저널로 마저 한다. 이을 수 없으면 `SUPERSESSION_INCOMPLETE` 로 멈춘다. 저널을 고치거나 치우지 않는다.

후속 세대는 쓴 예산을 되돌리지 않는다. 마지막 수리는 세대를 넘어 unit 당 한 번이다. 해제한 세대에서 완료였던 unit 은 다음 복구에서 반드시 재검증하며, 그 전에는 완료로 쓰지 않는다. 조회에 `replan.blocked` 가 있으면 그 `reason` 부터 해결한다. 해제 뒤의 계약 변경은 `CONTRACT_CHANGE_*` 절을 따른다.

**취소.** 사용자가 취소를 승인한 경우 원본의 `.claude/ALLOW_CHAIN_RECOVERY_CANCEL` 에 활성 복구 ID 한 줄을 적고 일반 실행한다. 대기 중인 native 요청이 없을 때 취소로 기록하며, 이미 바뀐 코드는 되감지 않고 증거도 남긴다. 취소는 격리일 뿐 예산이나 권한을 늘리지 않는다. 재시도나 재계획 때문에 취소할 필요는 없다.

**근거를 되살릴 수 없을 때.**

- 승인 전 계보 기록이 없는 것은 정지 사유가 아니다. `LINEAGE_UNPROVEN` 으로 그 unit 을 재실행한다.
- 봉인한 pack 과 저장소 어느 쪽에도 없는 git 객체, 바뀌거나 없어진 봉인·영수증·완료 기록은 백업이나 다른 clone 의 원본으로만 복원한다. 경로와 `reason` 을 사용자에게 보고하고 복원 여부를 묻는다.
- 원본이 없으면 러너는 계속 멈춘다. 이 경우를 건너뛰는 명령은 없다. 기록을 새로 만들거나, 활성 기록을 지우거나, 테스트를 생략하거나, 손으로 finalize 하지 않는다. worktree·index·브랜치와 남은 기록을 그대로 두고 처리 방침은 사용자가 정한다.

**이전 런타임에서 멈춘 피처.** 위 판정은 이 버전부터 쓴다. 이전 버전에 결속된 피처는 `RUNTIME_BINDING_MISMATCH` 절의 재결속을 먼저 한다. 재결속 뒤 조회가 판정 없이 마지막 검사 실패만 알리면(`verdict` null) 일반 실행을 한 번 한다. 모델 없이 판정이 기록되고, 그다음 조회에 후속 계획이 나온다.

**버린 워커 요청.** 호출 전 기록만 있고 호출 뒤 기록이 없는 unit 은, 바로 그 시도의 native 요청이 버려졌고(`discard` 또는 승인된 계약 변경) 끝났으며 남긴 변경이 없음이 기록으로 증명될 때만 `resume` 으로 계획에 들어간다.

**활성 복구 중에 버린 워커 요청.** 같은 증명이 있고 지금 작업 트리가 호출 전 tree 와 같으면, 재실행이 그 시도의 `worker-before.tree` 를 `.agent-work/recovery/approved/<id>/results/<unit>/discarded/<요청 ID>/` 로 옮기고 새 요청을 낸다. 복구를 다시 승인받지 않는다. 다음은 버렸더라도 `WORKER_OUTCOME_UNCERTAIN` 으로 멈추고 새 요청을 내지 않는다.

- 증명이 없는 시도. `detail` 이 아래 `reason` 을 함께 적는다
- 이미 수용한 결과가 있는 unit
- 사용자가 답한 질문을 전달한 요청
- 마지막 검사 실패 뒤의 추가 수정 시도
- `test-fix` 시도

**계획이 막힌 경우.** `--contract-impact --json` 은 `verdict` `NO_CANDIDATE` 와 함께 `chain_recovery.blocked` = `{unit, attempt, reason, evidence}` 를 낸다. 일반 미리 보기와 정지 `detail` 도 같은 사유를 적는다. `attempt` 는 `worker` 나 `test-fix-<n>`, `evidence` 는 확인할 기록의 경로(worktree 기준)다. 복구할 것이 없으면 `chain_recovery` 자체가 없다. 사유를 사용자에게 알리고, 기록을 만들거나 고쳐서 통과시키지 않는다.

`reason` 의 뜻:

- `DISCARD_RECORD_MISSING`: 이 시도를 버렸다는 보관 포인터나 요청 파일이 없다
- `DISCARD_RECORD_MISMATCH`: 포인터·요청·발행 기록의 ID·경로·역할·호출 지점·피처·worktree·state 가 서로 다르거나, 버린 시도에 결과 파일이 있다
- `TREE_MISMATCH`: 요청의 호출 전 tree 와 unit 의 기록이 다르거나, unit 시작 tree 와의 차이가 unit 범위 밖이다
- `WORKTREE_CHANGED`: 지금 작업 트리가 그 시도의 호출 전 tree 와 다르다(남은 변경)
- `REQUEST_MAY_BE_RUNNING`: 보낸 요청이고 거부도 결과 캡처도 확인되지 않아 Agent 가 아직 돌 수 있다
- `LATER_ATTEMPT`: 버린 요청 뒤에 이 unit 의 다른 호출(또는 어느 unit 인지 모르는 호출)이 기록돼 있다
- `CALL_RECORD_MISSING`: `worker-delivered.json` 이 없거나 틀렸거나 그 요청의 label 이 없다
- `TEST_FIX_UNFINISHED`: 끝나지 않은 test-fix 시도가 있다. 버렸더라도 증명되지 않는다
- `REQUEST_PENDING`: 처리되지 않은 native 요청이 있다. 그 요청부터 처리한다
- `QUESTION_PENDING`: 열린 DOC_GAP 이 있다. 그 질문부터 처리한다
- `COMPLETION_EVIDENCE_INVALID`: 완료 기록을 읽을 수 없거나 링크다
- `STATE_UNREADABLE`: 판정에 필요한 다른 상태를 읽을 수 없거나 판정 도중 바뀌었다

후속 계획(`replan.blocked`)에만 나오는 `reason`:

- `CONTRACT_CHANGE_INTERRUPTED`: 끝나지 않은 계약 변경 기록이 있다. 일반 실행이 기록대로 마저 한다
- `RETIREMENT_UNFINISHED`: 이전 시도의 보관이 끝나지 않았다. 일반 실행이 이어서 한다
- `UNRECORDED_TEST_OUTCOME`: 결과가 기록되지 않은 검사가 있다. 일반 실행으로 정리한다
- `ACTIVE_RECORD_MISSING`: 활성 복구 기록이 없다. 원래 기록을 복원한다

### `UNIT_TEST_RETRIES_EXHAUSTED` — exit 2 `NEED_USER`

unit 의 `targeted_test` 가 `MAX_TEST_RETRIES` 회 수정 뒤에도 실패. `units/<id>/targeted-test-NN.log` 를 정리해 사용자 보고(Unit 정적 검사가 설정돼 있고 같은 회차에 위반도 남았으면 detail 에 그 진단 로그가 함께 적힌다 — 한도는 둘이 공유한다)

### `UNIT_TEST_TIMEOUT` / `UNIT_TEST_INCONCLUSIVE` — exit 2 `NEED_USER`

unit 의 `targeted_test` 회차가 코드 위반이 아닌 이유로 끝났다. 러너는 테스트를 자기 프로세스 그룹에서 `TARGETED_TEST_TIMEOUT_SEC`(초, 기본 1800) 한도로 돌린다.
- `UNIT_TEST_TIMEOUT` — 한도를 넘겨 감시자가 그룹을 끝냈거나(원인 `watchdog`), 테스트 명령이 exit 124 로 끝났다(하위 실행기의 시간 초과 — 원인 `exit_124`).
- `UNIT_TEST_INCONCLUSIVE` — 감시자 없이 exit 125(하위 실행기가 결과를 확정하지 못함 — 원인 `exit_125`), exit 126·127(명령을 실행하지 못함: 권한·미설치·경로 — 원인 `exit_126`/`exit_127`, worktree 에 의존성·ignored 입력이 없는지 먼저 본다) 또는 exit 129 이상(신호 종료·크래시 — 원인 `signal`)으로 끝났다. 일반 실패 코드라도 로그에 `config.sh` 의 `TEST_ENV_FAILURE_PATTERN` 이 있으면(외부에서 멈춘 빌드 데몬, Docker 없음 등) 원인 `environment(<일치한 문구>)` 로 여기에 온다.

같은 회차에 Unit 정적 검사 위반이 있어도 이쪽이 우선한다. 워커·수정자를 부르지 않았고 수정 한도(`test_retries`)도 차감하지 않았다. done.json 은 쓰지 않았다.
보고할 것: detail 의 로그 경로(`units/<id>/targeted-test-NN.log`)·한도·원인·종료 코드·그룹 정리 여부. 실행 기록은 `units/<id>/targeted-test.history.jsonl` 의 `status`(`TIMEOUT`/`INCONCLUSIVE`)·`timeout_sec`·`cause`·`group_cleanup` 이다.
복구: 멈춘 원인(무한 대기·외부 의존·느린 테스트)을 확인한 뒤 같은 러너 명령으로 재실행한다. 유효한 워커 결과가 현재 tree 와 일치하면 워커 재호출 없이 targeted test 부터 다시 돈다. 테스트가 정상적으로 오래 걸리는 것이면 `TARGETED_TEST_TIMEOUT_SEC` 를 늘린다(진행 중인 피처에서 바꿔도 재합의 없음).
`group_cleanup` 이 `left` 면 테스트 프로세스 그룹이 정리 뒤에도 남아 있다 — 사용자가 직접 확인한다. 결과를 PASS 로 바꾸거나 기록을 고쳐 넘기지 않는다.

### `DESIGNER_SCOPE_VIOLATION` — exit 2 `NEED_USER`

디자이너(편집 역할)가 러너가 준 candidate·disposition 파일 밖의 source 작업 트리를 바꿈(CLI 종료코드와 무관). 검증자는 문서를 검증하는 역할이지 디자이너가 바꾼 구현 코드를 승인하는 역할이 아니므로 검증자로 넘기지 않는다. 자동 원복·같은 디자이너 자동 재호출 없음 — 호출 전 tree 를 `designer-scope.guard.json` 에 남기고, 복구 전 재실행은 모델 호출 0회로 같은 사유로 멈춘다.
사용자가 변경을 확인한 뒤 작업 트리를 그 tree 로 되돌리면 재개된다(candidate 까지 수용돼 있었다면 기존 재개 규칙대로 디자이너를 다시 부르지 않고 다음 검증 라운드로)

### `WORKER_OUTCOME_UNCERTAIN` — exit 2 `NEED_USER`

워커 CLI 가 non-zero 로 끝났고 이번 호출의 결과 JSON 이 없거나 깨졌는데 작업 트리는 바뀜(index·manifest·기준선·write-set 게이트는 모두 통과). 완료 여부를 알 수 없으므로 같은 워커를 자동 재호출하지 않고 변경도 원복하지 않는다 — 호출 전 tree 를 `worker-outcome.guard.json` 에 남기고, 복구 전 재실행은 모델 호출 0회로 같은 사유로 다시 멈춘다.
사용자가 변경을 확인한 뒤 작업 트리를 그 tree 로 명시적으로 되돌리면(`git checkout <tree> -- <경로>` 등, 러너는 하지 않는다) 재실행 시 워커가 다시 돈다. 결과 JSON 이 유효하면(parse·필드·DONE/UNDECIDED 모순 검사) non-zero 여도 이 사유가 아니라 `[WARN] CLI_EXIT_STATUS_MISMATCH` 로 기록하고 재실행 없이 진행한다(디자이너·수정자는 변경이 있으면 각각 다음 검증자·리뷰어에게 넘긴다;
`cli-anomalies.jsonl` 에 append, `usage.jsonl` 의 raw exit_code/success 는 그대로). **review-gap 워커 재개에서도 같은 사유를 쓴다**(가드 파일 없이 `doc-gap-resume.json` 의 `worker_run` 으로 판정, 모델 0회):
기록된 실행의 식별자가 지금의 리뷰 내용·미결정·사용자 결정·계약과 다르거나, 시작만 기록됐는데(STARTED) 결과 파일이 시작 기록 당시와 다른 내용으로 남아 있거나(유효한 JSON 인지와 무관 — CLI 가 실제로 돌았다, 게이트·세션 수용 완료 여부 불명. 빈 파일·파일 없음은 결과가 아니므로 tree 가 그대로면 워커부터 다시 돈다), 완료 기록(DONE)의 결과 파일이 기록 당시와 다르다.
**리뷰 대기(REVIEW_PENDING) 재개도 같은 증명을 요구한다** — `worker_run` 이 없거나 DONE 이 아니거나, 식별자·결과 파일 해시가 완료 기록과 다르면 리뷰로 들어가지 않는다(이 검증 이전에 만들어진 `worker_run` 없는 REVIEW_PENDING 체크포인트도 여기에 해당한다).
**빠른 검사 수정 턴(check-fix) 재개에서도 같은 사유를 쓴다**(`check-fix.pending.json`, 모델 0회): 그 턴이 CLI 호출 중에 중단돼 호출 후 tree 기록이 없거나 유효한 결과 JSON 이 없는데 작업 트리가 호출 전 tree 와 다르다. 변경을 확인하고 호출 전 tree 로 명시적으로 되돌린 뒤 재실행하면 검사부터 다시 돈다.
이때는 결과를 재사용하지도 워커를 자동 재호출하지도 않는다 — 사용자가 작업 트리와 `review-gap-result.json` 을 확인한 뒤, 그 호출을 버리고 새 리뷰부터 다시 하려면 사용자 승인 뒤 `--supersede-doc-gap <대상>`(detail 이 명령과 대상을 보인다)으로 체크포인트를 닫고 재실행한다(체크포인트를 손으로 고치지 않는다)

### `DOC_GAP_SCOPE_EXCEEDED` — exit 2 `NEED_USER`

구현 후 gap 의 사용자 해결이 허용 범위(원장 USER_DECISION append + 그 gap key 를 `resolved_gap_refs` 에 가진 approach DEC 의 추가·수정 + 러너가 적용한 범위 확장)를 벗어남(모델 0회): ① 그 밖의 정본 변경(implementation·units·다른 레코드), 원장 기존 줄 수정·삭제, 밑바탕 합의 무효 ② 리뷰 DOC_GAP 해결 과정에서 gap 해결로 확정할 수 없는 unit 계약 변경이 생김
— 해결 예외는 ⓐ gap 의 경로(체크포인트 `gaps[].paths` — 워커 미결정의 `paths` / 리뷰 issue 의 `code_refs`; 자유 문자열 `location` 은 표시용일 뿐 판정에 쓰지 않는다)가 scope 안인 unit 의 ⓑ 결정(DEC) 변경 가운데 ⓒ 그 DEC 의 `resolved_gap_refs` 에 그 gap key 가 있는 것에만 적용된다.
**이 검사는 지문을 고정하기 전에 한다** — 실패하면 체크포인트는 `WAITING_USER` 그대로이고(수리 지문 없음), detail 이 바뀐 unit·바뀐 DEC·연결된 key 를 구분해 알려 준다. 사용자가 DEC 를 되돌리거나 key 를 보완한 초안을 수용해 재실행하면 **같은 체크포인트에서 다시 평가**된다(체크포인트를 치우지 않는다).
앞서 해결한 gap 은 다음 gap 체크포인트의 `prior_gaps`(원본 리뷰 경로·내용 해시, 이슈 ID·key, 사용자 결정, 그 해결의 입력 지문)로 넘어가 같은 조건으로 계속 인정된다. 단 앞선 해결은 그 답 USER_DECISION 이 원장에 그대로 있고 원본 리뷰 JSON 이 기록 당시 내용이며 그 리뷰에 그 id 의 DOC_GAP 이 있을 때만 센다(연결이 깨지면 그 해결로는 덮지 않는다).
gap 과 연결되지 않은 unit 의 레코드, key 가 없는 DEC 변경은 덮이지 않고 그 unit 의 완료 체크포인트는 재사용되지 않는다(러너는 레코드와 gap 의 관계를 추정하지 않는다). detail 의 unit·레코드 목록을 사용자에게 보고하고, 의도하지 않은 변경이면 gap 발생 시점으로 되돌리는 초안을 수용한 뒤 재실행, gap 해결로 고친 DEC 인데 key 만 빠졌으면 사용자 확인 뒤 `resolved_gap_refs` 를 채워
재실행(둘 다 같은 체크포인트), gap 과 무관하게 의도한 변경이면 새 구현 제안이므로 사용자 승인 뒤 `--supersede-doc-gap <대상>`(detail 이 명령과 대상을 보인다)으로 체크포인트를 닫고 재실행(impl 재합의 → 그 unit 부터 변경 계약으로 다시 돈다). 이미 `WORKER_PENDING` 이상으로 고정된 체크포인트에서 정본을 다시 고쳤으면 러너는 새 지문을 묵시적으로 발급하지 않는다
— 고정 시점 상태로 되돌리거나 같은 명령으로 닫고 재실행한다. 오케스트레이터가 임의로 되돌리지 않는다
unit 워커 gap 을 풀려고 projection 이나 정본 changes 에 파일을 손으로 더했으면 되돌리고 `UNDECIDED` 절의 범위 확장 요청으로 다시 한다 — detail 에 요청 형식과 이 체크포인트의 값이 있다

### `DOC_GAP_LOCATION_UNRESOLVED` — exit 2 `NEED_USER`

gap 의 위치를 파일 경로로 확정할 수 없다(모델 0회, 체크포인트는 `WAITING_USER` 그대로) — ⓐ gap 해결로 바뀐 DEC 의 `resolved_gap_refs` 에 있는 key 의 gap, 또는 ⓑ 수리하려는 **현재 gap**(유효하지 않은 완료 unit 이 하나도 없어도 멈춘다. 앞서 해결된 `prior_gaps` 는 ⓑ 에 넣지 않는다).
`paths` 가 없는 옛 체크포인트에서만 생긴다 — 리뷰 gap 은 내용이 확인된 원본 리뷰의 `code_refs`, 그 밖에는 자유 문자열 위치를 해석하며(근거 참조 `basis_refs` 는 코드 위치로 쓰지 않는다), basename 뿐인 위치가 잠긴 scope·units manifest 의 파일 0개 또는 2개 이상과 맞는 경우다.
러너는 경로를 추정하거나 저장소를 검색하지 않고, 이것을 "무관한 unit 의 계약 변경"(`DOC_GAP_SCOPE_EXCEEDED`)으로 단정하지도 않는다. detail 의 원문·후보를 사용자에게 그대로 보고한다: 그 DEC 변경이 이 gap 의 해결이 아니면 되돌리고 재실행, 위치가 확정된 다른 gap 의 해결이면 그 key 를 `resolved_gap_refs` 에 넣고 재실행(같은 체크포인트), 그 gap 의 해결로만 설명되거나 ⓑ 이면 사용자 승인 뒤 `--supersede-doc-gap <대상>`(detail 이 명령과 대상을 보인다)으로 체크포인트를 닫고 재실행(
impl 재합의). 체크포인트를 손으로 고치지 않는다

### `DOC_GAP_SCOPE_EXTENSION_INVALID` — exit 2 `NEED_USER`

범위 확장 요청(`doc-gap-scope-extension.json`)을 적용할 수 없다(모델 0회, 체크포인트는 `WAITING_USER`, manifest 불변 — 적용 도중이면 기록된 지점에서 멈춤): 형식·버전·알 수 없는 필드 / `gap_tag`·`gap_impl_fingerprint` 가 이 체크포인트와 다름 / gap unit 키 없음 / 완료·진행 중이거나 gap unit 앞의 unit / 허용되지 않는 경로(하네스 게이트·VCS 영역·gitignore·디렉터리·conventions·이 계약의 요구 출처 파일·검사 정책 입력·이미 그 unit scope 에 있음·비정규 경로·glob) / projection 손편집(원본≠lock, gap 시점과 다름) / 리뷰·review-gap·verify 의 gap 또는 이미 수리된 체크포인트 / 이미 기록된 확장 위의 다른 요청 / 적용 도중 projection 이 적용 전·후 어느 쪽도 아닌 내용이 됨 / 확장을 기록한 뒤 그 gap 의 답 USER_DECISION 또는 정본 implementation 절이 바뀜 / 기록·적용 뒤 설정·무시 규칙이 바뀌어 추가 경로를 막아야 함(검사 정책 입력·gitignore 등) — 설정·무시 규칙을 기록 때로 되돌리거나 사용자 확인 뒤 impl 재합의.
답 결속 거부: 그 gap 의 마지막 답 USER_DECISION 이 gap 의 질문 문구를 담지 않음 / 답이 비었거나 꺾쇠 플레이스홀더(`<…>`) 그대로 / 답에 승인 목록 `scope_extension` 이 없음 / 그 목록이 요청 `unit_files` 와 unit·경로 집합으로 다름(detail 에 요청과 같은 목록 표기가 있다 — 사용자에게 그 목록을 확인받은 뒤 `--record-decision` 으로 답을 다시 기록한다. 기존 답이 있으므로 `replaces` 에 그 id 를 넣는다).
detail 의 사유를 사용자에게 보고하고, 요청을 고치거나(파일 목록은 사용자 확인) 의도하지 않은 변경을 되돌린 뒤 재실행한다. 분할·범위 자체를 바꿔야 하면 사용자 승인 뒤 `--supersede-doc-gap <대상>`(detail 이 명령과 대상을 보인다)으로 체크포인트를 닫고 재실행(impl 재합의). `doc-gap-resume.json` 의 `scope_extension`·projection·lock 을 손으로 고치지 않는다 — 적용 도중 중단은 재실행이 기록된 해시로 이어 간다

### `DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE` — exit 2 `NEED_USER`

범위에 더하려는 파일에 이 피처가 만들지 않은 변경이 있다 — 워커 진입 기준선(`worker-baseline.tree`)과 gap 시점 source tree 사이에 그 파일의 tree entry(내용·실행 권한·파일 종류)가 달라졌다(모델 0회, 확장 미적용 — 내용이 같고 mode 만 바뀐 것도 변경이다). 다른 세션·사용자의 변경일 수 있으므로 소유권을 확인하기 전에는 이 피처의 범위로 가져오지 않는다. 사용자와 변경의 소유자를 확인한 뒤 그 변경을 정리해 기준선과 같게 하거나, 그 파일을 요청에서 빼고 재실행한다. 자동 원복 없음. 이미 이 피처의 범위(`files`)에 있던 파일은 이 판정 대상이 아니다. gap 뒤의 작업 트리 변경은 이 사유가 아니라 `DOC_GAP_SOURCE_CHANGED` 다

### `RESOLVED_GAP_REPEATED` — exit 2 `NEED_USER`

unit 미결정을 사용자가 `decisions.jsonl` 에 답하고 러너가 재개한 워커 턴이, 그 **같은 ID·같은 질문·같은 위치**(`doc-gap-resume.json` 의 `<unit-id>#<n>` ↔ 답 USER_DECISION 의 `link.key`, `decision_needed` 와 `location` 문자열 완전 일치)를 다시 `undecided` 로 냈다.
재개 프롬프트의 `[RESOLVED GAPS]` 블록에 ID·원 질문·답·그 key 를 가진 DEC id 가 들어갔는데도 반복한 것이므로 판정은 **세션 수용(`role_session_accept`) 앞**에서 하고 그 턴은 수용하지 않는다 — 자동 재시도·세션 초기화·자동 원복 없이 멈춘다. 근거는 `units/<id>/resolved-gap-repeated.json`(ID·답·반환된 항목·결과 경로·반복 턴 전/후 tree `expected`/`observed`).
재실행은 사용자가 그 턴의 코드 변경(`git diff <expected> <observed>`)을 확인하고 **작업 트리를 `expected` 로 되돌린 뒤**에만 같은 세션의 워커 턴으로 돈다(가드가 자동 비활성화; 파일 삭제는 복구가 아니다 — 가드 파일만 지우고 재실행하면 재개 턴 직전의 체크포인트 `source_tree` 검사가 `DOC_GAP_SOURCE_CHANGED` 로 모델 호출 0회에 멈춘다.
approach DEC 를 더 고쳐야 하면 사용자 승인 뒤 `--supersede-doc-gap <대상>`(detail 이 명령과 대상을 보인다)으로 체크포인트를 닫고 impl 재합의). 표현만 비슷한 **새** 질문, 같은 문구라도 **다른 위치**의 미결정은 완전 일치가 아니므로 정상 `UNDECIDED` 다. 이미 확정된 세션에 남은 반복 턴의 문맥은 되돌릴 수 없어 재개 프롬프트 서열(합의 문서 → 현재 코드 → 세션 기억)이 덮는다

### `WORKER_SESSION_MISMATCH` — exit 2 `NEED_USER`

Feature Worker 세션의 전제가 기록과 다르다(모델 호출 0회). 러너는 다른 전제의 세션을 자동 resume 하지도, 자동으로 fresh 세션을 만들지도 않는다. detail 이 다음 중 어느 경우인지 알려 준다.
- 세션 전제 불일치: cli·모델·effort·Codex 서비스 등급(`WORKER_SERVICE_TIER` 의 유효값 — 저널에 없으면 미설정)·워커 규칙 지문이 `worker-session.json` 저널과 다르거나, 저널의 버전이 다르다.
- 수용된 세션 소실·불일치: 저널의 세션 ID 와 CLI 세션 파일이 다르거나, `session_bound=true` 인데 세션 파일(codex 는 세션 원장)이 없거나, 원장은 확정됐는데 저널이 미결속이다.
- 런타임 재결속 뒤: 지문 차이가 끝난 재결속의 버전 차이로만 설명되면 멈추지 않는다. 다음 워커 호출 직전에 옛 세션 기록을 `.gen<N>` 으로 보관하고 새 세대의 세션을 시작한다. 규칙도 함께 바뀌었거나 옛 버전 디렉터리가 설치돼 있지 않으면 이 reason 으로 멈춘다. 옛 버전은 `RUNTIME_VERSION_MISSING` 절대로 다시 설치한다.
- 세션 교체(handoff) 검증 실패: `worker-handoff.json` 이 스키마와 다르거나 없거나, 계약 지문이 현재 규칙·프롬프트와 다르거나, 이관 시점 tree 와 현재 작업 트리가 다르다.
  이관 시점 tree 와만 다르면(리뷰가 승인한 수정·사용자 편집이 그 뒤에 쌓인 경우) detail 이 바뀐 경로와 승인 값을 준다. 바뀐 경로와 diff 를 사용자에게 보이고 의도한 변경이라는 답을 받은 뒤 `.agent-work/worker-handoff.accept` 에 그 값 한 줄을 쓰고 같은 명령으로 재실행한다. 완료 unit 과 계약은 그대로이고 새 세션이 지금 tree 에서 이어 간다.
  값은 그 저널·이관 기록·두 tree 에만 맞는다. 그 뒤에 작업 트리가 또 바뀌면 새 값으로 다시 묻는다. 이관 시점 tree 가 저장소에 없으면 값을 내지 않는다.

detail 을 그대로 보고하고 멈춘다. 복구 방식은 사용자가 정한다: 설정·규칙·세션 파일·작업 트리를 기록 시점으로 되돌린 뒤 재실행(같은 세션으로 재개)하거나, 의도한 변경이면 `--new` 등 재시작 방식을 명시한다.
오케스트레이터는 `worker-session.json`·`worker-handoff.json`·세션 파일·체크포인트를 손으로 고치지 않고, 작업 트리를 대신 되돌리지 않는다. 사용자 승인 없이 승인 값을 쓰지 않는다.
세션 저널·결속·교체 계약의 원문은 `pipeline-contracts.md` 의 "구현 단위 직렬 실행 (worker stage)" 절이다 — 이 reason 에서는 그 절도 함께 읽는다.

### `WORKER_SESSION_MISSING` — exit 2 `NEED_USER`

`worker-session.json` 저널이 없는데 이전 fresh-워커 체계의 세션 파일이나 완료된 unit 체크포인트가 남아 있다(예전 방식의 실행이거나 저널 삭제, 모델 호출 0회). 러너는 예전 실행을 단일 워커 세션으로 묵시적으로 마이그레이션하지 않고, 자동으로 fresh 세션을 만들어 잇지도 않는다.
detail 을 보고하고 사용자가 고르게 한다: ① `--new` 로 새로 시작, ② 이어 돌리려면 사용자가 작업 디렉터리에 `worker-session.migrate` 마커 파일(정확한 경로는 detail 에 있다)을 만들고 재실행(마커는 1회 소비되고, 유효한 완료 체크포인트는 건너뛰고 첫 미완료 unit 부터 새 세션으로).
마커는 사용자의 명시적 선택이므로 오케스트레이터가 묻지 않고 만들지 않는다. 계약 원문은 `pipeline-contracts.md` 의 "구현 단위 직렬 실행 (worker stage)" 절이다 — 이 reason 에서는 그 절도 함께 읽는다.

### `COST_BUDGET_EXCEEDED` — exit 2 `NEED_USER`

config.sh 의 `FEATURE_MAX_COST_USD` 또는 이번 역할의 `ROLE_MAX_COST_USD` 에 지출이 닿아, 러너가 다음 새 유료 호출(legacy CLI 호출·native 요청 발행·App Server 새 turn)을 만들기 전에 멈췄다 — 요청·turn 파일이 없고 상태·결과·누적 지출은 그대로다.
detail 의 지출(종류별: 자식·부모 귀속, 옆에 공유·창 안 미귀속·추정 불가·미관측 세션)·예산·다음 호출(role·model·effort·label)을 그대로 보고하고 사용자 선택을 받는다: config.sh 의 예산을 올리고 같은 명령을 재실행하거나 여기서 멈춘다.
금액은 API 표준 요금 환산 추정치이고, 진행 중인 자식 요청·부모 세션 요청은 예산을 넘을 수 있다(hard cap 아님). 모델·effort 를 낮추거나 `--new`·세션 교체·재전송으로 우회하지 않는다 — 재개·새 리뷰 attempt·세대 교체로 누적 지출은 줄지 않는다.
native dispatch 직전(PreToolUse)의 재검사가 같은 사유로 거부하면 요청은 PREPARED 그대로다 — 요청 파일을 손으로 고치지 않고 거부 사유를 보고한다. 사용자가 config.sh 의 예산을 올리거나 지운 뒤 같은 명령을 재실행하면 러너가 그 PREPARED 요청의 예산 기록(cost_budget)만 새 값으로 바꿔 다시 안내하고, 재검사는 새 예산을 쓴다.

### `COST_BUDGET_UNOBSERVED` — exit 2 `NEED_USER`

`COST_BUDGET_UNOBSERVED_POLICY="stop"` 이고, 예산이 걸린 범위에 비용을 모르는 부분(추정 불가 usage 행·전사를 읽지 못한 부모 세션·원장에 행이 있어도 이번 수집이 온전히 읽지 못한 부모 세션(전사 사라짐·원장 요청이 지금 전사에 없음·중간 손상 줄)·부모 원장 수집 실패)이 있어 다음 새 유료 호출 전에 멈췄다. 모르는 비용을 0 달러로 세지 않기 때문이다.
detail 을 보고하고 사용자가 고른다: 원인(가격표에 없는 모델·전사 경로)을 확인하거나, 정책을 `warn` 으로 바꿔 경고만 남기고 진행하거나, 멈춘다. 나머지 규칙은 `COST_BUDGET_EXCEEDED` 와 같다.

### `ENV_ERROR` — exit 1

원인 확인 후 재실행. 진행 금지

- detail 에 `검증자 응답 오류로 중단` 이 있으면 검증자의 응답이 형식·근거 규칙을 어긴 것이다. 계약과 코드는 바뀌지 않았고 고칠 것도 없다. detail 이 재실행을 안내하면 같은 명령을 한 번 재실행한다(검증자 1회분의 비용이 다시 든다). 새 검증자는 형식 요건만 다시 받고 버린 응답의 내용은 받지 않는다. 같은 입력에서 두 번째부터는 detail 이 재실행하지 말라고 알린다. 그때는 `reviews/validator-<target>-round-NN.rejected.json` 의 위반을 모두 사용자에게 보고하고 결정을 받는다.
- `PROJECT_PATH_INVALID` · `RUNTIME_VERSION_*` · `RUNTIME_BINDING_*` · `RUNTIME_REBIND_INCOMPLETE` · `MIGRATION_INTERRUPTED` 는 러너가 무언가를 쓰기 전에 멈춘 것이다. 그래서 `run-state.json`·결과 블록·`[SKILL REFERENCE]` 줄이 없고 stdout/stderr 의 `[FAIL]` 줄이 전부다. 이전 실행의 `run-state.json` 을 이번 결과로 읽지 않는다.
- 로그에 `CODEX_TURN_UNCERTAIN` · `CODEX_TURN_RESULT_UNCONSUMED` · `SESSION_RESUME_UNCERTAIN` · `SESSION_BACKEND_MISMATCH` · `CODEX_APP_SERVER_*` 가 있으면 Codex 역할 호출(App Server backend)이 멈춘 것이다.
  `references/codex-app-server.md` 를 읽고 그 절차를 따른다. 그대로 재실행해도 모델 호출 0회로 같은 사유가 나온다 — 호출 기록(`.session-<key>.codex-turn.json`)·세션 원장을 손으로 고치거나 지우지 않고,
  `codex-app-server.sh discard` 를 스스로 실행하지 않으며, `CODEX_BACKEND` 를 바꿔 우회하지 않는다. `status`/`reconcile`(조회 전용) 결과를 사용자에게 보고하고 결정을 받는다.
- detail 이나 출력의 `[FAIL]` 줄이 아래 코드로 시작하면 그 절을 따른다.

### `RUNTIME_ARTIFACT_INVALID` — exit 1 (ENV_ERROR)

설치된 Rust 런타임(`bin/` 의 `feature-contract`·`feature-codex-app-server`·`runtime-manifest.json`)이 검증을 통과하지 못했다. detail 의 `RUNTIME_ARTIFACT_INVALID:` 뒤 첫 낱말이 실패한 검사다(`manifest`·`presence`·`regular`·`executable`·`sha256`·`size`·`target`·`runtime-info`·`kind`·`abi`·`generation`). 러너 시작(G0)에서 멈추며 모델 0회다. 실행 파일·manifest 를 손으로 고치거나 지우지 않는다. Node.js 는 계약 명령에 쓰이지 않는다.

- **공용 런타임**: 시작할 때의 버전 전체 검증은 통과했는데 그 뒤 이 프로세스에서 실행 파일이 바뀌었거나 실행할 수 없게 됐다(`changed` 포함). 같은 명령을 한 번 다시 실행해 손상이 남아 있는지 본다 — 남아 있으면 시작 검증이 `RUNTIME_VERSION_INVALID` 로 멈추므로 아래 그 절의 복구를 따른다.
- **프로젝트 사본**: 그 사본으로 진행 중인 피처가 있으면 사본이 나온 커밋의 `install.sh` 로 사본을 복원한다(지금의 `install.sh` 는 사본을 만들지 않는다). 진행 중인 피처가 없으면 `feature-skill init` 으로 공용 런타임으로 옮긴다.

### `PROJECT_PATH_INVALID` — exit 1

공용 런타임이 원본 저장소, 실행할 작업 트리, 설정 파일 가운데 하나를 확정하지 못했다. 아무것도 쓰지 않았고 모델 호출은 0회다. 다른 저장소나 공용 설치 위치로 대신 넘어가지 않는다. 메시지가 경로와 이유를 적는다.

- "프로젝트 설정이 없다": 초기화하지 않은 프로젝트다. 사용자에게 알리고 그 프로젝트에서 `feature-skill init` 을 실행한다(`--plan` 으로 만들 파일을 먼저 볼 수 있다).
- "git working tree 안이 아니다": 프로젝트나 그 피처 worktree 안에서 다시 실행한다.
- "working tree 의 루트가 아니다"·"같은 저장소가 아니다"·"원본이 다르다": 환경 변수 `FEATURE_PROJECT_ROOT`·`FEATURE_ORIGIN_ROOT` 가 다른 프로젝트를 가리키는지 먼저 본다. 변수가 없는데 기록(`runtime.json`·`feature.json`)의 원본이 다르면 저장소를 옮겼는지 사용자에게 묻는다. 기록을 손으로 고치지 않는다.
- "피처 worktree 안에서 시작할 수 없다": 새 피처는 메시지가 적은 원본에서 시작한다.

### `RUNTIME_VERSION_INVALID` — exit 1

설치된 버전의 파일이 `release-manifest.json` 과 다르거나(코드 뒤 첫 낱말이 실패한 검사다 — `manifest`·`listing`·`missing`·`additional`·`regular`·`mode`·`sha256`·`host`·`name`·`artifact`), 그 manifest 가 피처의 결속에 적힌 해시와 다르다. 피처 상태를 쓰기 전에 멈췄고 모델 호출은 0회다. 다른 버전으로 이어 가지 않는다.

1. `feature-skill status` 로 어느 버전이 무효인지 확인해 사용자에게 보고한다. 버전 디렉터리의 파일을 손으로 고치지 않는다.
2. 기본 버전이 손상됐고 급히 새 피처를 시작해야 하면 `feature-skill rollback <정상 버전>` 으로 기본만 바꿀 수 있다. 손상된 버전에 결속된 피처는 그대로 기다린다.
3. 복구는 같은 커밋을 다시 설치하는 것이다. `feature-skill update` 는 손상된 버전을 덮어쓰지 않으므로 사용자가 먼저 옮긴다. `feature-skill update <그 버전의 커밋>` 을 실행하면 옮길 `mv` 명령과 소스 저장소의 명령으로 다시 설치하는 명령을 값까지 채워 출력한다. 두 명령을 차례로 실행한다.
4. 다시 설치하면 그 버전이 기본이 된다. 원래 기본으로 돌리려면 `feature-skill rollback` 을 실행한다. 그다음 처음의 명령을 재실행한다.

다시 설치한 뒤에도 해시가 결속과 다르면 실행 파일의 바이트가 처음 빌드와 다른 것이다(`update --runtime-dir` 로 설치했던 버전이면 그때의 런타임 디렉터리를 쓴다). 결속을 고쳐 맞추지 않고 사용자에게 보고한다.

### `RUNTIME_VERSION_MISSING` — exit 1

피처가 결속된 버전이 이 기기의 저장소에 없다. 피처와 다른 버전은 그대로이고 모델 호출은 0회다.

메시지의 `… update <커밋>` 을 실행하면 같은 id 로 다시 설치된다. 그 커밋이 소스 저장소에 있어야 한다(없으면 사용자가 fetch 한다). 설치하면 그 버전이 기본이 되므로 `feature-skill rollback` 으로 되돌린 뒤 처음의 명령을 재실행한다. `FEATURE_SKILL_HOME` 이 다른 저장소를 가리켜 없는 것으로 보일 수 있으니 메시지의 저장소 경로도 확인한다.

### `RUNTIME_REF_UNSUPPORTED` — `feature-skill update` exit 1

지정한 커밋에 공용 런타임을 만드는 코드가 없다(공용 설치가 생기기 전의 커밋이다). 설치하지 않았고 기본 버전도 그대로다. 공용 설치를 지원하는 이후의 커밋이나 브랜치를 지정한다. 소스 저장소의 `main` 이 오래됐으면 사용자가 그 저장소를 먼저 갱신한다 — `update` 는 fetch 하지 않는다.

### `RUNTIME_BINDING_INVALID` / `RUNTIME_BINDING_MISSING` — exit 1

피처가 어느 버전으로 시작했는지 믿을 수 있는 기록이 없다. 아무것도 쓰지 않았고 모델 호출은 0회다. 버전을 추측하거나 기본 버전으로 이어 가지 않는다.

- `RUNTIME_BINDING_INVALID`: 메시지가 적은 기록(worktree 의 `.agent-work/runtime.json`, archive 의 `finalize.json`·`manifest.json`·`agent-work/runtime.json`)을 읽을 수 없거나, 모르는 형식이거나, archive 의 사본끼리 다르다.
- `RUNTIME_BINDING_MISSING`: 공용 배치의 작업 트리에 피처의 진행 상태는 있는데 `.agent-work/runtime.json` 이 없다.

파일 경로를 사용자에게 보고하고, 사용자가 원래 내용(백업 등)을 되돌린 뒤 같은 명령을 재실행한다. 기록을 새로 만들거나 다른 피처의 것을 복사하지 않는다. 되돌릴 수 없으면 그 피처를 이어 갈지 버릴지 사용자가 정한다. `--new` 는 결속을 바꾸거나 만들지 않으므로 해결이 아니다.
이관한 프로젝트의 원본에서 `--feature` 없이 실행해 `RUNTIME_BINDING_MISSING` 이 났으면 종전 설치가 원본에 남긴 실행 기록 때문이다 — 피처는 `--feature <id>` 로 시작한다.

### `RUNTIME_BINDING_MISMATCH` — exit 1

피처가 결속된 버전이 아닌 런타임을 직접 실행했다(버전 디렉터리나 프로젝트 사본의 스크립트를 경로로 부른 경우, 또는 같은 피처를 두 버전이 동시에 처음 시작한 경우의 진 쪽). 아무것도 바꾸지 않았고 모델 호출은 0회다. 이 실행은 결속을 바꾸지 않는다.

메시지가 적은 결속 버전의 스크립트를 같은 인자로 실행하거나, 버전을 골라 주는 `feature-skill run --feature <id> …` 를 쓴다. 이 세션이 다른 버전의 문서를 읽고 있었다는 뜻이기도 하므로 `feature-skill entry --feature <id>` 를 다시 실행해 나온 `SKILL.md` 를 읽고 이어 간다.

**멈춘 피처를 새 버전으로 옮기기(재결속).** `feature-skill update` 나 `runtime.json` 수정은 진행 중인 피처의 버전을 바꾸지 않는다. 고친 런타임이 꼭 필요한 피처만 사용자 승인 뒤 옮긴다. 공용 배치에만 있고, 프로젝트 사본에는 결속이 없어 대상이 아니다.

1. 새 버전을 설치한다(`feature-skill update`). 대상은 rebind 명령을 실행한 버전이며, `feature-skill` 은 기본 버전으로 실행된다.
2. 원본 체크아웃에서 `feature-skill rebind --feature <id>` 로 조회한다. 결속·대상 버전, 상태 지문, `rebind_id`, `compatibility`, `hold`, `next` 가 나오고 권위 파일은 바뀌지 않는다.
3. `compatibility=compatible` 이고 `hold` 가 없을 때만 조회 결과를 사용자에게 보이고 승인받는다. 원본의 `.claude/ALLOW_RUNTIME_REBIND` 에 `rebind_id` 한 줄을 쓴다.
4. `feature-skill rebind --feature <id> --apply` 를 실행한다. 끝나면 일반 실행으로 같은 피처를 잇는다. 계약·완료 unit·복구 기록·사용량은 그대로다.

- `compatibility=unsupported`: 새 버전이 `unsupported=` 의 기록을 읽지 못한다. 기록을 고치지 않고 결속된 버전으로 계속한다. `unchecked` 는 러너가 실행 중이라 판정하지 않은 것이다.
- `RUNTIME_REBIND_HELD`(exit 2): 실행 중인 러너, 남은 native 요청, 확정되지 않은 Codex 호출, 끝나지 않은 계약 변경·세대 교체, 바뀐 권위 파일이 있다. 줄마다 적힌 해결 절차 뒤 다시 실행한다. 적용 도중의 보류는 러너 잠금을 쥔 채 머무른다.
- `RUNTIME_REBIND_REFUSED`(exit 1): 승인 파일이 없거나 지금 상태의 ID 와 다르거나, 대상이 될 수 없는 배치·버전이다. 메시지의 원인을 해소하고 다시 조회한다.

### `RUNTIME_REBIND_INCOMPLETE` — exit 1

재결속이 도중에 끊겼다. 저널이 끝날 때까지 새 버전의 러너는 어느 모드로도 시작하지 않고, 결속이 이미 바뀌었으면 옛 러너는 `RUNTIME_BINDING_MISMATCH` 로 멈춘다. 모델 호출은 0회다.

메시지의 명령(`rebind --feature <id> --apply`)을 원본에서 다시 실행하면 끝나지 않은 단계부터 잇는다. 자동으로 되돌리지 않는다. 옛 러너가 남아 있다고 하면 그 pid 가 끝난 뒤 다시 실행한다. 저널(`.agent-work/runtime-rebind/<rebind_id>/`)·`runtime.json`·pid 없는 `.runner.lock` 을 손으로 고치거나 치우지 않는다.

### `MIGRATION_HELD` — `feature-skill init` exit 2

프로젝트 사본(종전 설치)으로 시작한 피처가 남아 있어 공용 런타임으로의 이관을 미뤘다. 아무것도 바꾸지 않았다. 종전 설치로 기존 피처와 새 피처를 계속 실행할 수 있다.

출력된 피처마다 상태와 이어가는 명령을 사용자에게 보고한다. 보류는 다음 중 하나로 그 상태가 없어졌을 때만 풀린다.

- 종전 설치로 피처를 끝까지 마친다. `DONE` 뒤에는 사용자 승인을 받아 같은 명령에 `--finalize` 를 붙인다.
- 필요 없는 피처의 worktree 를 사용자가 직접 지운다(`git worktree remove <경로>`). 오케스트레이터가 대신 지우지 않는다.

"진행 중인 피처를 조사하지 못했다" 면 함께 나온 오류의 원인을 고친다. 그 뒤 `feature-skill init` 을 다시 실행한다. 보류를 건너뛰는 옵션은 없고, 종전 피처를 공용 버전에 결속하지 않는다.

### `MIGRATION_INTERRUPTED` — exit 1

종전 설치를 옮기던 `feature-skill init` 이 도중에 끊겨 저널 `.agent-work/migration.json` 이 남아 있다. 종전 설치와 공용 배치 어느 쪽도 완전하지 않으므로 피처를 시작하지 않았다. 모델 호출은 0회다.

그 프로젝트에서 `feature-skill init` 을 다시 실행한다. 최종 검사 전에 끊겼으면 종전 설치로 되돌린 뒤 이관을 처음부터 다시 하고, 검사 뒤였으면 마지막 단계만 마친다. `init` 이 같은 코드로 멈추면 메시지가 적은 원인(옛 파일 자리에 생긴 다른 파일, 이관이 놓은 뒤에 사용자가 고친 파일, 읽을 수 없는 저널 등)을 사용자에게 보고한다. 저널을 지우거나 고치지 않는다. 옛 파일은 `.agent-work/archive/embedded-install/` 아래에 있다.

## 재개 규칙 — 재개 지점 선택 · 지문 · 체크포인트

재실행은 항상 같은 명령이다(`--feature <id>`, 수동 `--worktree`/`--branch` 를 썼다면 그 인자도 같이). 러너가 `run-state.json`의 stage 힌트와 실제 산출물(합의 체크포인트 `consensus-design.json`/`consensus-impl.json`의 PASS + 현재 입력 지문 + 참조 리뷰 JSON 내용, `worker-result.json` + `units/<id>/done.json`, `approved.fingerprint`)을 교차
확인해 재개 지점을 스스로 고른다 — 오케스트레이터가 단계를 지정하지 않는다. impl 이상으로 가려면 design PASS **또는 design 에스컬레이션의 유효한 사용자 수리**(`user-escalation-resume-design.json` 이 `USER_RESOLVED` 이고 수리 시점에 고정한 입력 지문이 현재와 같음
— `consensus_stage_accepted`)가, worker 이상으로 가려면 impl PASS 또는 impl 사용자 수리가 현재 입력(design: 정본 request·design 절 + scope=design USER_DECISION, impl: request·design·implementation·approach·units 절 + scope=design·impl USER_DECISION
— downstream 은 upstream 결정을 상속하지만 upstream 은 downstream 결정을 보지 않는다. 지문은 canonical 레코드에서 계산하므로 TOON 표현·key 순서는 영향이 없다)에 대해 유효해야 하며, 계약을 고쳐 수용하고 재실행하면 해당 합의부터 다시 돈다. 두 지문 모두 그 worktree 의 `conventions.md` 내용을 포함한다(없으면 고정 부재 표지)
— conventions 가 바뀌면 이전 design·impl PASS 는 재사용되지 않고 design 부터 다시 검증된다. 예외는 하나다: `conventions.md` 가 피처 범위(`feature-scope` 의 `files` — lock 이 있으면 lock)에 정확히 들어 있으면 이 피처의 산출물이므로, 워커 기준선(`worker-baseline.tree`)이 생긴 뒤에는 합의·unit 전역 계약·승인 계약 문서·워커 세션 지문이 작업 트리 파일 대신 **기준선의 내용**을
쓴다(`conventions_contract_content`) — 워커가 고친 규칙으로 피처가 자기 입력을 무효로 만들지 않는다. 범위 밖이거나 기준선이 없으면 예외가 없다(종전대로 무효). 역할 프롬프트에는 항상 작업 트리의 현재 파일이 들어간다: 리뷰어·수정자·새 세대 워커는 본문 그대로, 같은 세션을 잇는 워커 재개 턴은 파일이 기준선과 달라졌을 때 `[PROJECT CONVENTIONS — 현재 파일 전문]` 블록으로 받는다(`[round N]` 같은 합의 이력 줄은 여전히 어느 지문에도
들어가지 않는다). **계약이 바뀌어도 재합의하지 않는 경우는 두 가지 사용자 결정 경로뿐이다.** ① **합의 단계 에스컬레이션 수리**: 순수 `ASK_USER` 로 멈춘 뒤 사용자가 모든 정책 질문에 답하면(`--apply-decision` 또는 수동 반영) 합의 루프가 `user-escalation-resume-<target>.json` 을 `WAITING_USER → USER_RESOLVED` 로 수리하고 그 시점의 입력
지문(`resolved_input_fingerprint`)을 고정한다 — 이후 재실행·중간 종료 뒤 재개·`consensus-loop.sh` 단독 실행 모두 지문이 같으면 그 단계 검증자·디자이너 0회다. `USER_RESOLVED` 는 검증자 PASS 와 다른 provenance 다(합의 체크포인트·리뷰 JSON 을 위조하지 않는다).
수리 뒤 계약·결정·범위·conventions·계약 버전이 달라지면 무효(`SUPERSEDED`)이고 정상 재합의다. ② **구현 후 DOC_GAP 해결**: `doc-gap-resume.json` 이 pending(WAITING_USER/WORKER_PENDING/REVIEW_PENDING)이면 impl 지문 추론보다 먼저 `doc-gap` 경로로 간다
— 러너가 승인 근거 또는 사용자 답과 DEC 동기화를 확인하면 러너가 그 시점의 impl 입력 지문을 `resolved_impl_fingerprint` 로 고정하고(기존 validator PASS 는 위조·덮어쓰기하지 않는다, `base_consensus_review` 가 그 PASS 를 가리킨다 — impl 이 사용자 수리로 워커에 들어온 경우에는 `base_kind=USER_RESOLVED` 로 그 수리 체크포인트의 리뷰·수리 지문을 밑바탕으로 든다), 이후 impl PASS 가 stale 이어도 그
지문이 현재 입력과 같으면 impl 로 되돌리지 않는다(`impl_docs_accepted`). 그 뒤 계약을 또 고치면 지문이 달라져 정상적으로 impl 재합의를 거친다. 즉 최초 구현 전 source of truth 는 합의된 계약 정본이고, 인용만 사용하면 그 정본을 유지한다. 새 사용자 결정은 원장과 approach DEC에 반영한다.
WAITING_USER 동안은 모델을 부르지 않으며, 프로세스가 워커 직전/직후/리뷰 직전에 죽어도 다음 실행은 체크포인트 단계(WORKER_PENDING → 워커, REVIEW_PENDING → 리뷰)부터 잇는다(review-gap 워커 결과는 `doc-gap-resume.json` 의 `worker_run` 이 증명할 때만 재호출 없이 재사용한다
— 실행 식별자[리뷰 경로 + 리뷰 내용 + 미결정 ID + 사용자 결정 + 수리 시점 impl 입력 지문의 해시]가 같고, 완료 기록(DONE)이 있고, 호출 전 tree 가 체크포인트 source tree 이고, 현재 tree 가 기록된 after tree 이고, 결과 파일이 기록 당시 내용의 유효한 DONE 일 때.
코드 변경이 없던 실행도 같은 조건이다. `review-gap-*.tree`·`review-gap-result.json` 만으로는 판정하지 않는다 — 앞 gap 의 워커가 코드를 바꾸지 않았으면 그 파일들이 다음 gap 의 tree 와 전부 같기 때문이다. 새 gap 이 기록되면 체크포인트에 `worker_run` 이 없으므로 그 gap 의 워커는 반드시 다시 돈다.
불확실하면 `WORKER_OUTCOME_UNCERTAIN`). review 이상으로 가려면 `implementation-units.lock.json` 이 있을 때 모든 unit 의 `done.json` 이 유효해야 한다. 문서 합의 루프는 stage 보다 잘게 `consensus-design.json` / `consensus-impl.json` 에 round 와 다음 단계(`VALIDATOR_PENDING` / `DESIGNER_PENDING` / `PASS`)를 기록한다
— 검증자가 끝난 뒤 디자이너 호출이 실패(모델 ID 오류 등)하면 재실행은 같은 리뷰 JSON 으로 디자이너만 다시 부르고, 디자이너 candidate 가 수용된 뒤 죽었으면(입력 지문 불일치) 같은 수정을 반복하지 않고 다음 검증 라운드로 간다. PASS 도 입력 지문과 함께 캐시되어 입력이 그대로이고 참조 리뷰가 실제 현재 계약의 PASS 이면 검증자를 다시 부르지 않는다.
지문은 세 종류다: editable(대상 계약 절 + 원장 — 스냅샷·diff 와 같은 집합, 디자이너 부분 실행 감지), upstream(design 은 request 절, impl 은 request·design 절, + 사용자 결정
— 바뀌면 저장된 리뷰가 무효라 Round 1 부터), PASS(입력 절 전체 + 사용자 결정 — 이후 DISPOSITION 이 쌓이거나 stage 가 올라도 PASS 가 무효화되지 않음). 체크포인트 포맷은 `scripts/lib/runtime.sh`의 `CONSENSUS_CHECKPOINT_VERSION`/`REVIEW_CHECKPOINT_VERSION`으로 따로 버전을 매기며, 지문 의미가 바뀌면 올린다
— 다른 버전의 체크포인트는 지문을 비교하지 않고 처음(Round 1 / 새 attempt)으로 돌아간다. `ASK_USER` 로 멈추면 마지막 리뷰·정책/기술 blocker를 `user-escalation-resume-<target>.json`에 남긴다. 순수 기술 한도/교착은 `consensus-technical-<target>.json`을 남긴다
— 이 초기화는 재검증 예약이 아니다: 순수 정책 질문만 답해 해결한 경우 검증자 호출 없이 진행하고, 기술 주장을 포함하면 독립적으로 재검증한다. 구현 리뷰 루프도 같은 구조로 `review-impl.json` 에 attempt·round·다음 단계(`REVIEWER_PENDING` / `FIXER_PENDING` / `APPROVE`)와 작업 트리 지문을 기록한다
— 리뷰어가 `REQUEST_CHANGES` 를 낸 뒤 수정자 호출이 실패하면 재실행은 같은 attempt 에서 기존 리뷰 JSON 으로 수정자만 다시 부르고, 수정자가 코드를 일부 고친 뒤 죽었거나 러너가 수정자 disposition 을 원장에 붙였으면(작업 트리 + 정본·원장 지문 불일치) 다음 리뷰 라운드로 간다.
수정자가 완료된 뒤(`REVIEWER_PENDING`) 외부 변경이 들어왔으면 종결 검토에 섞이지 않도록 새 attempt 의 Round 1 로 간다. `APPROVE` 는 작업 트리만의 지문이 그대로이고 참조 리뷰가 실제 현재 계약의 APPROVE 이면 재사용하고, 바뀌었으면 새 attempt 를 시작한다.
러너도 verify 로 바로 들어가기 전에 같은 조건(`impl_approval_current`: 체크포인트 APPROVE + 계약·포맷 버전 + 트리 지문 + `approved.fingerprint` 일치 + 실제 APPROVE 리뷰)을 확인하고, 아니면 review 부터 다시 간다. `DEADLOCK`/`MAX_ROUNDS`/`DOC_GAP` 종료 시 체크포인트는 초기화된다(리뷰어 DOC_GAP 은 `doc-gap-resume.json` 에 리뷰 경로·attempt/round·source tree 를 따로 남긴다).
구현 리뷰의 `DEADLOCK`/`MAX_ROUNDS` 는 초기화 전에 `review-escalation-resume.json` 을 남기고, 결정 수용 전에는 리뷰어·수정자를 부르지 않는다(`REVIEW_ESCALATION`) — 재진입은 수용된 결정이 연결한 새 attempt 이거나, `--new-review-attempt` 로 대기를 닫은 새 attempt Round 1 이다.
수용된 FIX/DISPUTE 는 새 attempt 로 이어지고, 그 attempt 의 승인 체크포인트 계약 문서 지문은 결정 식별 해시(`review-resolution`)를 함께 든다 — 연결 없는 attempt 의 지문은 종전과 같다. 리뷰 결정은 계약을 바꾸지 않으므로 위 두 사용자 결정 경로와 달리 합의 지문과 무관하다.

### `NATIVE_AGENT_RESTART_REQUIRED` — agent 정의를 이 세션이 등록했다는 근거가 부족하다

`CLAUDE_BACKEND=native` 에서 러너가 native 역할의 agent 정의(`.claude/agents/` 의 파일)가 메인 Claude Code 프로세스(`CLAUDE_PID`) 시작 전에 있었다고 확인하지 못했다.
detail 은 정의마다 사유 하나를 단다. `(이번 실행이 새로 만듦)`·`(이번 실행이 고쳐 씀)` 은 이번 실행이 정의를 썼다, `시작 후 수정` 은 정의가 그 프로세스 시작 뒤에 수정됐다, `수정 시각을 읽지 못함` 은 파일 시각을 읽지 못했다, `정밀도 부족: 선후 불명` 은 두 시각이 너무 가까워(같은 시각 포함, 또는 초 단위 추정만 있음) 선후를 정할 수 없다는 뜻이다. 시각 사유는 파일 수정 시각과 프로세스 시작 시각을 함께 보인다(`ps 추정 ±1초` 는 정밀 조회가 안 된 시작이다).
러너는 요청을 만들지 않고 멈췄다. 피처 시작 때의 확인은 Codex 검증자 같은 유료 호출보다 먼저 한다. 모델 호출은 0회이고, dispatch 할 것도 없다. `PREPARED` 요청이 남아 있으면 그 요청은 그대로 둔다. 합의·리뷰 루프를 단독으로 실행했을 때는 같은 사유가 `NEED_USER` 가 아니라 exit 43 과 `[STOP] NATIVE_AGENT_RESTART_REQUIRED` 줄로 온다. 대응은 같다. 정의 이름은 공용 런타임에서 `feature-<역할>-<내용 id>`, 프로젝트 사본에서 `feature-<역할>` 이다. detail 이 "정의 파일이 없다" 또는 "내용이 요청 발행 때와 다르다" 면 재시작 전에 정의 복구가 먼저다. 사용자 결정 뒤 요청 발행 때 설정으로 `prepare-agents` 를 실행하거나, 설정 변경이 의도였다면 `discard` 한다(`references/native-agent.md`).

- detail 이 세션을 연 폴더가 다르다고 하면 재시작만으로는 풀리지 않는다. Claude Code 는 세션을 연 폴더와 그 상위, 홈의 `.claude/agents/` 만 읽는다. 상위 폴더에서 연 세션에는 프로젝트의 정의가 등록되지 않아 Agent 호출이 `Agent type '…' not found` 로 끝난다. detail 이 알려 주는 프로젝트 폴더에서 세션을 새로 열어 달라고 요청한다.
- 그 밖의 네 사유는 대응이 같다. detail 의 정의와 사유를 사용자에게 보여 주고 **Claude Code 세션 재시작(같은 대화 재개)** 을 요청한다. 재시작한 세션에서 같은 명령을 재실행한다. 같은 세션에서 기다리거나 재시작 없이 다시 돌려도 두 시각의 순서는 바뀌지 않으므로 같은 사유로 멈춘다. `수정 시각을 읽지 못함` 이면 그 파일이 있고 읽을 수 있는지 먼저 확인한다.
- 정의 파일을 손으로 고치거나 수정 시각을 바꾸지 않는다. 다른 Agent·`claude -p`·backend 변경으로 대체하지도 않는다. 예방과 판정 근거는 `references/native-agent.md` 의 "agent 정의 사전 준비" 가 기준이다.

### `NATIVE_CONTINUATION_UNAVAILABLE` — 결과 뒤 자동 재개 감시자를 띄우지 못했다

러너가 exit 42 전에 띄우는 자동 재개 감시자(`scripts/native-continuation.sh`)가 시작 확인을 하지 않았다. dispatch 안내는 출력되지 않았고 요청은 `PREPARED` 그대로다(모델 호출 0회). detail 의 원인과 감시자 로그(`.agent-work/native-agent/continuation/<id>.supervisor.log`)를 사용자에게 보고하고, 해소한 뒤 같은 명령을 재실행한다. 감시 없이 진행하려면 사용자 결정 뒤 `FEATURE_NATIVE_CONTINUATION=manual` 로 실행한다(`references/native-agent.md` "자동 재개").

- `WAKE_BUDGET_CONFLICT`: 깨우기 훅의 timeout 이 이 요청의 대기 예산보다 짧다. detail 에 필요한 값과 감지한 설정 파일·matcher·timeout 이 있다. 사용자에게 `.claude/settings.json` 의 `PostToolUse` `Agent`·`SendMessage` 두 항목을 고치게 하거나(배포 값 43200) 대기 설정을 낮춘다. 설정을 대신 고치지 않는다.
- `DELIVERY_HOOKS_MISSING`: 훅이 등록되지 않았거나 유효하지 않다(깨우기 훅의 동기 등록, 알림 훅의 `async` 등록, 조건부, 비활성, 구버전 훅, 읽을 수 없는 설정 파일).
- `WAKE_RECORD_INVALID`: 살아 있는 감시자의 기록에서 예산을 읽지 못했다. detail 의 `cancel` 명령으로 그 세대를 멈춘 뒤 같은 명령을 재실행한다.

### `NATIVE_PENDING_CONTRACT_STALE` — 남은 native 워커 요청 위에서 합의가 무효가 됐다

native 워커 요청(unit 워커·verify worker-fix·check-fix·review-gap)이 처리되지 않은 채, 계약 정본·결정 원장·요청 출처가 바뀌어 design 또는 impl 합의 PASS 가 무효가 됐다. 러너는 그 요청을 dispatch·수용하지 않고, 재합의 검증자도 부르지 않았다(모델 호출 0회, 요청 state 그대로). 재합의 게이트를 건너뛰고 옛 계약으로 만든 요청을 이어 가지 않기 위해서다. 결정 원장은 append-only 라 되돌릴 수 없다(지우면 `DECISION_JOURNAL_TAMPERED`). 새 계약으로 가려면 사용자 결정 뒤 그 요청을 `discard` 한다 — `PREPARED` 는 바로, `DISPATCHING` 이후면 Agent 가 멈췄는지와 작업 트리가 호출 전 tree 인지 먼저 확인한다(`references/native-agent.md`). 그다음 재실행하면 무효가 된 단계부터 다시 합의한다. 요청을 자동으로 버리거나 바뀐 계약을 옛 요청에 덮어쓰지 않는다.

### `NATIVE_RESULT_REJECTED` — native Agent 결과 불수용

`CLAUDE_BACKEND=native` 에서 캡처된 Agent 결과(또는 남아 있는 pending 요청)가 현재 요청과 결속되지 않았다. 러너는 결과를 수용하지 않았고 자동 재호출·자동 원복·자동 fresh 도 하지 않았다 — 그대로 재실행하면 모델 호출 0회로 같은 사유가 나온다.

- detail 의 코드(`NATIVE_MODEL_MISMATCH`·`NATIVE_PROMPT_HASH_MISMATCH`·`NATIVE_STALE_REQUEST`·`NATIVE_READONLY_VIOLATION`·`NATIVE_PENDING_MISMATCH` 등)를 그대로 사용자에게 보고하고 멈춘다. 코드별 의미와 복구(`native-agent-bridge.sh discard <request_id>` — 사용자 승인 뒤, 작업 트리가 호출 전 상태일 때만)는 `references/native-agent.md` 가 기준이다.
- `NATIVE_DISPATCH_DENIED` 는 결과가 아니라 **dispatch 자체가 실행 전에 거부된** 경우다(다른 PreToolUse 훅·권한 규칙·사용자 거절 — Agent 미실행, 요청 state 는 `DISPATCHING` 그대로). 거부 사유를 그대로 보고하고 멈춘다. 거부한 훅을 끄거나 모델·Agent 를 바꿔 다시 보내지 않는다. 사용자가 원인을 해소한 뒤에만 `native-agent-bridge.sh redispatch <request_id>` 로 같은 요청을 되돌리고, 아니면 `discard` 한다.
- `Agent type '…' not found`(Agent 정의 미발견)로 돌아온 dispatch 는 `NATIVE_DISPATCH_DENIED` 가 아니다. 요청이 `DISPATCHING` 이면 러너는 거부 종류가 함께 있어도 실행 여부 불명(`UNKNOWN`)으로 보고 exit 42 로 대기한다 — 세션을 재시작한 뒤에도 다시 dispatch 하지 않고, `redispatch` 는 거절된다. 사용자와 실행 여부를 확인한 뒤 `discard` 로만 정리하고, 세션을 다시 시작한 다음 재실행한다. 요청이 `PREPARED` 그대로면 세션 재시작 뒤 그 dispatch 를 한 번 보낸다(`references/native-agent.md`). `CLAUDE_PID` 를 볼 수 있는 러너는 등록 증거가 없는 정의로 요청을 만들지 않는다(위 `NATIVE_AGENT_RESTART_REQUIRED`).
- 결과를 직접 다시 쓰거나, 요청·캡처·세션 원장(`.agent-work/native-agent/`, `.session-*.native.json`)을 손으로 고쳐 진행시키지 않는다. exit 42 `NATIVE_AGENT_REQUIRED` 는 이 절이 아니라 `references/native-agent.md` 의 반복 절차를 따른다.
