#!/usr/bin/env bash
# =============================================================
# feature 파이프라인 러너 — 교통정리기 (agent 가 아니다)
# 파일 경로: .claude/skills/feature/scripts/feature-run.sh
# 사용법 (저장소 루트에서):
#   feature-run.sh [--feature <id>] [--new [--archive-as <이름>]] [--branch <이름>] [--worktree <디렉터리>] [--new-review-attempt]
#   feature-run.sh --feature <id> --finalize [--accept-merge <merge tree>]
#   feature-run.sh --feature <id> --reapprove
#   feature-run.sh --feature <id> --finalize-diagnose [--archive-dir <archive 디렉터리>]
#   feature-run.sh --feature <id> --apply-unapproved [--plan] [--resolve-conflict <경로>=feature|source ...] [--accept-merge <merge tree>]
#   feature-run.sh [--feature <id>] --contract-impact
#   feature-run.sh [--feature <id>] --contract-draft | --contract-show
#   feature-run.sh --feature <id> --cost-report [--json]
#     --cost-report: 읽기 전용 비용 조회(모델·훅·러너 락·파일 쓰기 0) — 자식 호출(usage_summary)과 부모 오케스트레이터(결속 세션 전사를 메모리에서 다시 읽은 값,
#                 scripts/lib/parent-usage.sh)를 출력한다. --json 이면 JSON 하나. 실행 중에도 쓸 수 있다(원장 parent-usage.jsonl 은 갱신하지 않는다).
#   feature-run.sh [--feature <id>] --review-resolution <결정 JSON>
#   feature-run.sh [--feature <id>] --record-decision <입력 JSON>
#     --feature : 피처 전용 worktree 를 id 로 결정론적으로 확정(권장, scripts/feature-worktree.sh)
#     --finalize: DONE 된 피처 worktree 의 결과(B→F delta)를 원본 working tree 에 커밋 없이 3-way 반영하고 worktree·브랜치를 정리.
#                 사용자 승인 뒤에만 실행한다. 파이프라인 stage 가 아니며 DONE 의 의미를 바꾸지 않는다.
#                 병합 결과 M 이 검사한 F 와 다르면(원본의 다른 변경과 합쳐짐) M 을 격리 사본에서 정상 verify 명령으로 모델 없이 검사한다 — 실패면 반영하지 않고,
#                 검사를 못 돌렸으면(INCONCLUSIVE·TIMEOUT·위험도 판정 불가) --accept-merge <M> 으로 사용자가 정했을 때만 반영한다.
#     --finalize-diagnose: 기존 반영 archive(정상·미승인·러너 밖 수동 반영)와 지금 원본을 읽기 전용으로 대조한다 — 피처 delta 경로마다 있음/없음/달라짐,
#                 반영 이후 피처 밖에서 바뀐 경로, 판정(APPLIED_INTACT / FEATURE_DELTA_PRESENT / NOT_APPLIED / UNDETERMINED). 아무것도 쓰지 않고 다시 적용하지 않는다.
#     --reapprove: DONE 뒤 worktree 범위 안 코드가 바뀌어 승인 지문이 무효인 피처를 기존 리뷰(새 attempt Round 1)·verify 로 재승인한다(유료 리뷰어 호출 —
#                 사용자 승인 뒤에만). 모델 0회 사전 판정(반영된 finalize 기록·승인 지문·합의/구현 입력)을 지나면 .agent-work/reapprovals.jsonl 에 기록하고
#                 review RUNNING 으로 전이한다. 기존 worktree 만 쓴다(없으면 만들지 않고 거부). --new / --finalize / --contract-impact / --new-review-attempt 와 함께 쓸 수 없다.
#                 run-state 가 DONE 이 아니면 경고만 하고 일반 재개 규칙대로 진행한다.
#     --apply-unapproved: 사용자 수용(USER_ACCEPTED_UNAPPROVED — 리뷰 미승인)으로 끝난 피처를 finalize 엔진의 미승인 모드로 원본에 커밋 없이 반영한다(worktree 보존).
#                 --resolve-conflict <경로>=feature|source (반복): 3-way 충돌 경로마다 사용자가 고른 쪽 내용으로 결과 tree 를 만든다(충돌 경로 전부를 지정해야 한다).
#                 --plan 은 읽기 전용 계획, --accept-merge 는 병합 결과가 검사한 tree 와 다를 때 계획이 보인 그 tree 를 검사 없이 반영하겠다는 사용자 결정.
#     --review-resolution : 구현 리뷰 DEADLOCK/MAX_ROUNDS(REVIEW_ESCALATION) 대기에 대한 사용자 결정(FIX/DISPUTE/CONTRACT_CHANGE/STOP/ACCEPT_CURRENT)을 러너가 검증해 원장에 수용하고
#                 이어서 진행한다(scripts/lib/state/review-resolution.sh). 검증 실패·STOP 은 모델 0회로 대기 상태 그대로 멈춘다. --new / --finalize / --contract-impact /
#                 --reapprove / --new-review-attempt 와 함께 쓸 수 없다.
#     --record-decision : 열린 대기(워커·리뷰 DOC_GAP, 합의 ASK_USER/DEADLOCK/MAX_ROUNDS)의 사용자 답을 원장에 기록하고 끝낸다(scripts/lib/state/decision-record.sh, 모델 0회).
#                 질문·scope·link·id·시각은 체크포인트에서 채운다. 기존 worktree 만 찾고 러너 락·무결성 게이트는 일반 실행과 같다. run-state·last-result.json·체크포인트·정본은
#                 바꾸지 않고, 합의 통과·gap 해결·범위 확장 적용은 다음 일반 실행이 판정한다. 다른 모드와 함께 쓸 수 없다.
#                 종료 코드: 0 DECISION_RECORDED·DECISION_UNCHANGED / 3 DECISION_INPUT_INVALID / 1 인자·worktree·락 / 무결성 게이트는 기존 사유 그대로.
#     --contract-draft : 계약 정본을 TOON 으로 encode 해 .agent-work/contract-draft.toon 과 기준 sha(.base)에 쓴다(초안이 있으면 덮지 않는다). 수용은 다음 일반 실행.
#       --replace-draft : 있던 초안을 contract-drafts/ 아래로 보관하고 새로 쓴다. --from-candidate <파일> : 정본 대신 범위 변경으로 거부된 디자이너 candidate 를 초안으로 쓴다(사용자 승인 뒤).
#     --contract-show  : 계약 정본을 TOON 으로 stdout 에 낸다. 둘 다 기존 worktree 만 찾는 읽기 전용 모드다(부트스트랩·락·run-state 없음, 모델 0회).
#     --worktree: 피처 전용 git worktree 에서 실행(권장). 없으면 --branch 로 생성. 다른 세션의 미커밋 변경과 물리적으로 분리.
#     --new     : 이전 피처 산출물을 archive/ 로 mv 하고 처음부터 시작
#     --branch  : 워커 진입 전 해당 브랜치가 없으면 생성·체크아웃
#     --new-review-attempt : 리뷰 단계에 한정한 **명시적 새 리뷰 시도**. REVIEW_OUTPUT_INVALID(리뷰어 출력 계약 위반)의 무효 기록이나, 열린 구현 리뷰 결정 대기
#                 (REVIEW_ESCALATION·RESOLVED·CONTRACT_CHANGE_PENDING — review-escalation-resume.json)를 닫고(SUPERSEDED, 보존) 새 attempt Round 1(새 세션)로 리뷰한다.
#                 피처 전체를 다시 시작하는 --new 가 아니며, 둘 다 없으면 아무 효과가 없다. 이 실행의 첫 리뷰 루프 호출에만 적용된다.
#     --contract-impact : 미리 보기(모델·검사 명령 0회, run-state·체크포인트·지문 불변 — 쓰는 것은 파생물 .unit-contract/·contract-evidence.json(초안이나 용어 파일이 있을 때)·live.log·실행 중 러너 락뿐). 지금 문서 상태로 재실행하면 어느 합의가 무효가 되고 어느 unit 이
#                 다시 실행되는지(바뀐 참조 절·뒤 unit 사슬 포함)와, 진행된 unit 이 참조해 고치면 안 되는 절의 목록을 출력하고 끝낸다. 파이프라인 stage 가 아니다.
#                 워커 진입 뒤 합의 문서를 고치기 전(동결 절 확인)·고친 뒤 재실행 전(영향 확인)에 쓴다. 기존 worktree 를 찾아 검증만 한다 — 부트스트랩하지 않고
#                 안전 게이트 설정도 복사하지 않는다(누락은 보고만). run-state 가 DONE 이면 일반 재실행은 아무것도 다시 돌리지 않으므로 '잠재적 영향'으로 구분해 보고한다.
#                 끝나지 않은 계약 변경 적용·보관·복원 기록이 있으면 복구·계획 없이 CONTRACT_CHANGE_INTERRUPTED(exit 2)로 멈춘다(복구는 일반 실행의 G0).
#   인자 없이 다시 실행하면 run-state.json 의 stage 에서 재개한다. 합의·리뷰 루프는 자체 체크포인트
#   (consensus-<target>.json, review-impl.json)로 round/substep 까지 이어가며, stage 결정은 consensus_stage_accepted(검증자 PASS 또는
#   합의 에스컬레이션의 유효한 사용자 수리 USER_RESOLVED)로 교차 확인한다.
#
# 상태 전이 (결정론적 제어만 담당):
#   preflight → design → impl → worker → review → verify → done
#   design : consensus-loop.sh design
#   impl   : consensus-loop.sh impl        (계약 정본 stage IMPL — implementation·approach·units 절 필요)
#            design/impl 의 사용자 에스컬레이션(ASK_USER | DEADLOCK | MAX_ROUNDS)은 user-escalation-resume-<target>.json(WAITING_USER)을 남긴다.
#            사용자가 모든 blocker 에 [USER-QUESTION][scope=<target>][escalation=<id>] 답을 추가하면 그 단계 검증자·디자이너 0회로
#            USER_RESOLVED → 다음 단계(design → impl 은 impl 합의를 정상 수행, impl → worker). 답 전·일부 답은 모델 0회 NEED_USER.
#            USER_RESOLVED 는 검증자 PASS 가 아니며 review/verify/DONE 게이트는 그대로다.
#   worker : implementation-units.json 을 lock 으로 확정하고 units 배열 순서대로 **직렬** 실행 — Feature 전체를 **하나의 Worker
#            세션**(worker-invoke.sh 의 FEATURE_WORKER_SESSION, 저널 worker-session.json)이 턴 단위로 이어 간다: unit 마다
#            같은 세션의 워커 턴(worker-unit.md, 결과 JSON DONE|UNDECIDED) → targeted_test(실패 시 같은 세션에 unit 범위 수정 → 재테스트)
#            → context-updates.json(워커·수정 결과의 context_updates 를 순서대로 보존) → units/<id>/done.json.
#            Unit 정적 검사(선택 — config.sh UNIT_CHECK_CMD, 엔진은 scripts/fast-check.sh): 설정돼 있으면 unit 의 targeted test 앞에서 그 unit 이 바꾼 파일을 대상으로 한 번 실행한다.
#            위반은 targeted test 실패와 같은 수정 턴 1회로 함께 고치고(한도 MAX_TEST_RETRIES 공유), 실행 오류는 워커 없이 사용자(UNIT_CHECK_ERROR). 미설정이면 생략 로그만 남는다.
#            unit 사이에 이어지는 것은 worktree 의 코드 + 합의 문서 + 같은 Worker 세션의 대화 문맥 + implementation-context.json(앞 unit 이
#            확정한 사실의 압축 색인 — 세션 기억은 source of truth 가 아니고 이 색인·문서가 체크포인트다). unit 별 리뷰·수정자·설계는 없다.
#            Unit N 이 끝나기 전에는 N+1 을 시작하지 않는다 — 다음 unit 시작 권한은 러너만 갖는다.
#            병렬·DAG·우선순위·worker pool 없음. 재실행은 첫 미완료 unit 부터(유효한 결과 + after-tree 일치 + **워커가 받은 계약 == 현재 계약**이면 워커 재호출 없이 테스트부터).
#            unit 유효 계약(scripts/lib/contract/unit.sh "unit 유효 계약 스냅샷"): unit 마다 references 가 가리키는 문서 절 본문·그 unit 의 사용자 결정·unit JSON(local)과
#            request/conventions/묶이지 않은 결정(global)을 최초 워커 호출 직전에 스냅샷한다. 네 지점이 같은 지문을 본다 — ① 완료 체크포인트 건너뛰기 전
#            ② 과거 worker-result 로 테스트부터 재개하기 전 ③ done.json 확정 전 ④ review/verify/DONE 진입 전. local 이 바뀐 unit 만 stale 이 되어
#            [UNIT TURN]/[CHANGED CONTRACT](실제 diff)를 받은 워커 턴 + targeted test 뒤에만 새 done.json 이 생긴다. 다른 unit 의 독립 절 변경은 영향이 없다.
#            전역 입력만 바뀌었거나(영향 unit 을 코드가 정하지 않는다), 스냅샷 없는 과거 산출물이거나, references 를 해석할 수 없으면 모델 0회로
#            UNIT_CONTRACT_IMPACT_REQUIRED — 사용자가 unit-contract-impact.json(version 2, 러너가 내준 target_fingerprint 포함)으로 영향 unit 을 확정한다(추가 LLM 분석 없음).
#            모든 unit 완료 후 unit 결과를 worker-result.json 으로 합쳐 기존 전체 review 로.
#   review : impl-review-loop.sh (리뷰어 게이트 → FIX_CODE 만 수정자 → 종결 검토)
#            DOC_GAP → 사용자(REVIEW_DOC_GAP, doc-gap-resume.json), DEADLOCK/MAX_ROUNDS → 사용자 리뷰 결정(REVIEW_ESCALATION, review-escalation-resume.json —
#            합의 단계 에스컬레이션과 다른 상태다. 답은 원장(decisions.jsonl)이 아니라 --review-resolution 으로만: FIX·DISPUTE 는 합의·unit 계약 입력을 바꾸지 않고
#            새 리뷰 attempt(FIX → 수정자부터, DISPUTE 만 → 리뷰어부터)로 잇는다. CONTRACT_CHANGE 는 계약을 바꾼 뒤 기존 재합의 경로)
#            리뷰어 출력 계약 위반 → 사용자(REVIEW_OUTPUT_INVALID, reviews/invalid-review.json) — 일반 재실행은 리뷰어 0회로 같은 진단(검사기를 고쳤으면 저장된 출력을
#            로컬 재검증), 새 리뷰는 --new-review-attempt 로만(구현 리뷰 결정 대기도 같은 옵션으로 결정 없이 닫는다). CLI 결과 불확실(결과 JSON 없음 — ENV_ERROR, codex resume marker 유지)과 다른 상태다.
#            프로젝트 빠른 검사(선택 — config.sh FAST_CHECK_CMD, scripts/fast-check.sh): 리뷰 루프가 리뷰어를 부르기 직전마다(첫 리뷰 전·수정자 뒤·재개·승인 재사용 전)
#            한 번 실행한다. 미설정이면 생략 로그만 남고 종전 흐름이다. 규칙 위반(루프 exit 5) → 리뷰어 0회로 돌아오고 기존 워커 수정 1회
#            (worker-check-fix.md, 한도 MAX_TEST_RETRIES — 피처 누적) → review 재진입(검사부터) → 통과한 코드만 리뷰. 한도 소진 → 사용자(FAST_CHECK_RETRIES_EXHAUSTED).
#            실행 오류(루프 exit 6: 도구 누락·타임아웃·해석 불가 종료 코드·읽기 전용 위반) → 자동 수정 없이 사용자(FAST_CHECK_ERROR).
#            설정돼 있으면 verify 로 바로 재개하는 실행도 review 를 지난다(승인 재사용 전에 검사를 다시 돌린다 — 리뷰어 호출은 없다).
#   doc-gap: 구현 후 DOC_GAP 재개 경로(doc-gap-resume.json 이 pending 인 동안 impl 지문 추론보다 우선). impl consensus 는 최초 워커 진입 전
#            사전 게이트일 뿐이고, 워커·리뷰어가 구현 중 발견한 DOC_GAP/USER_DECISION 은 사용자 결정이 최종이다 — 검증자·디자이너 재호출 없음.
#            WAITING_USER(답 전 — 모델 0회) → 답·approach 동기화·source tree 불변 확인 → WORKER_PENDING(unit 이면 그 unit 부터 worker stage,
#            리뷰 이슈면 review-gap 워커 1회가 DOC_GAP 결정 + 같은 리뷰의 FIX_CODE 를 함께) → REVIEW_PENDING → review → RESOLVED.
#   verify : 승인 지문 → (선택) 위험도별 추가 검증 RISK_VERIFY_CMD → TEST_CMD → LINT_CMD → 지문 재확인
#            실패 → worker-fix(최대 MAX_TEST_RETRIES) → review → verify
#            위험도별 추가 검증(선택 — 프로젝트 명령 하나가 위험도 판정 + 추가 검증): 위반 → 위와 같은 worker-fix 경로·같은 한도 / 실행 오류 → 사용자(RISK_VERIFY_ERROR) /
#            위험도 UNKNOWN·needs_human → 사용자(RISK_VERIFY_NEEDS_USER). verify 에 들어올 때마다 다시 실행한다(성공 캐시 없음). 미설정이면 종전 그대로다.
#   done   : DONE 기록 → 완료 알림 → 비용 보고 → 사후 분석 보고서(post-run-report.json — scripts/post-run-report.sh, 모델 호출 0회, 실패해도 DONE 유지).
#            이미 DONE 인 재실행은 모델·검증 명령을 부르지 않고, 보고서가 없을 때만 기존 기록에서 다시 만든다.
#            지문 STALE → review (연속 2회면 사용자 반환)
#
# 종료 코드 / run-state.json status:
#   0 DONE        완료
#   2 NEED_USER   사용자 판단 필요 (reason: ASK_USER | DEADLOCK | MAX_ROUNDS | UNDECIDED(워커 DOC_GAP/USER_DECISION) | REVIEW_DOC_GAP | DOC_GAP_SOURCE_CHANGED | DOC_GAP_SCOPE_EXCEEDED |
#                 DOC_GAP_LOCATION_UNRESOLVED(gap 위치를 파일 경로로 확정할 수 없음 — 범위 위반과 구분, 체크포인트는 WAITING_USER 유지) |
#                 DOC_GAP_SCOPE_EXTENSION_INVALID(unit 워커 gap 의 범위 확장 요청이 허용 범위·형식 밖이거나 적용 도중 manifest·결정이 바뀜) |
#                 DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE(범위에 더하려는 파일에 이 피처가 만들지 않은 변경 — 소유권 확인 전 미적용) |
#                 UNIT_TEST_COMMAND_INVALID(unit 진입 때 targeted test argv[0] 을 실행할 수 없음 — 워커 호출·retry 차감 없음) |
#                 TEST_RETRIES_EXHAUSTED | VERIFY_TIMEOUT(최종 verify 가 한도 초과·exit 124 — 수정 턴 없음) |
#                 VERIFY_INCONCLUSIVE(최종 verify 가 exit 125·신호로 끝나 결과를 확정할 수 없음 — 수정 턴 없음) | APPROVAL_STALE_REPEATED | FOREIGN_WORKTREE_CHANGE | SCOPE_VIOLATION | REVIEW_OUTPUT_INVALID |
#                 REVIEW_ESCALATION(구현 리뷰 DEADLOCK/MAX_ROUNDS — 사용자 리뷰 결정 대기) | REVIEW_RESOLUTION_INVALID(결정 입력 거부) |
#                 REVIEW_RESOLUTION_STALE(수용한 결정의 전제가 바뀜) | REVIEW_CONTRACT_CHANGE_PENDING(CONTRACT_CHANGE 뒤 계약 그대로) |
#                 REVIEW_RESOLUTION_TAMPERED(편집 역할이 리뷰 결정 기록을 바꿈) |
#                 FAST_CHECK_RETRIES_EXHAUSTED(빠른 검사 규칙 위반이 자동 수정 한도 뒤에도 남음) | FAST_CHECK_ERROR(빠른 검사 실행 오류 — 자동 수정 없음) |
#                 UNIT_CHECK_RETRIES_EXHAUSTED(Unit 정적 검사 위반이 unit 수정 한도 뒤에도 남음) | UNIT_CHECK_ERROR(Unit 정적 검사 실행 오류·읽기 전용 위반) |
#                 UNIT_CHECK_STALE_VIOLATION(완료된 unit 이 바뀐 검사 명령으로는 위반 — 워커 자동 재호출 없음) |
#                 RISK_VERIFY_RETRIES_EXHAUSTED(위험도별 검증 위반이 수정 한도 뒤에도 남음) | RISK_VERIFY_ERROR(검증 실행 오류·결과 JSON 없음) |
#                 RISK_VERIFY_NEEDS_USER(위험도 UNKNOWN 또는 프로젝트가 사람의 확인을 요구) |
#                 SCOPE_MANIFEST_CHANGED | SCOPE_BASELINE_CHANGED | UNITS_MANIFEST_CHANGED | UNIT_SCOPE_VIOLATION |
#                 UNIT_TEST_RETRIES_EXHAUSTED | UNIT_TEST_TIMEOUT(targeted test 가 한도 초과·exit 124 — 수정 턴 없음) |
#                 UNIT_TEST_INCONCLUSIVE(targeted test 가 exit 125·신호로 끝나 결과를 확정할 수 없음 — 수정 턴 없음) | UNIT_CHECKPOINT_CHAIN_STALE | UNIT_CONTRACT_IMPACT_REQUIRED | UNIT_CONTRACT_STALE | WORKER_OUTCOME_UNCERTAIN | DESIGNER_SCOPE_VIOLATION |
#                 CONTRACT_TAMPERED | DECISION_JOURNAL_TAMPERED | REQUEST_SOURCE_CHANGED | LEGACY_FEATURE_CONTRACT | DESIGNER_CANDIDATE_REJECTED(합의 루프 state) | DESIGNER_CANDIDATE_APPROVAL_REQUIRED(워커 진입 뒤 candidate 가 완료 작업을 새로 무효화 — 초안으로 넘김) |
#                 CONTRACT_PREFLIGHT_ERROR(프로젝트 계약 preflight 실행 오류 — 초안·디자이너 candidate 모두 수용 없음) |
#                 RESOLVED_GAP_REPEATED(이미 사용자가 결정한 unit 미결정을 워커가 같은 질문으로 재반환 — 자동 재시도 없음) |
#                 WORKER_SESSION_MISMATCH(세션 전제 불일치 — 자동 resume·자동 fresh 금지) | WORKER_SESSION_MISSING(이전 fresh-워커 실행의 묵시적 마이그레이션 금지) |
#                 CONTRACT_CHANGE_APPROVAL_REQUIRED | CONTRACT_CHANGE_UNKNOWN | CONTRACT_CHANGE_BLOCKED(보호 상태의 계약 변경 후보 — 수용 전 계획, scripts/contract-change.sh) |
#                 CONTRACT_CHANGE_PLAN_STALE | CONTRACT_CHANGE_NOT_APPLICABLE | CONTRACT_CHANGE_PLAN_UNKNOWN(--contract-change-apply 거부 — 아무것도 바꾸지 않음) |
#                 CONTRACT_CHANGE_INTERRUPTED(적용 기록이 남았는데 정본이 적용 전·후 어느 쪽도 아니거나 기록이 승인 계획과 다름 · 적용 이력이 온전하지 않아 적용을 시작하지 않음) | CHECKPOINT_MISSING(완료 작업이 기대는 체크포인트 근거 유실))
#   3 NEED_DOCS   오케스트레이터가 계약 초안을 써야 함 (reason: DESIGN_MISSING | IMPL_DOCS_MISSING | CONTRACT_DRAFT_INVALID | CONTRACT_INVALID | DECISION_JOURNAL_INVALID |
#                 DECISION_INPUT_INVALID(--record-decision 입력 거부 — 원장 불변))
#   1 ENV_ERROR   환경·CLI 오류(RUNTIME_ARTIFACT_INVALID 포함)
#   1 (state 없음) 공용 배치의 시작 거부 — RUNTIME_VERSION_INVALID(버전이 release-manifest.json 과 다름) · PROJECT_PATH_INVALID(원본·실행 루트·설정 파일을 확정할 수 없음) ·
#                 RUNTIME_BINDING_INVALID · RUNTIME_BINDING_MISSING · RUNTIME_BINDING_MISMATCH(피처가 결속된 버전이 아니거나 그 기록을 믿을 수 없음 — lib/binding.sh. 프로젝트 사본도 결속된 피처는 거부한다).
#                 아무것도 쓰기 전이라 run-state·결과 블록이 없다
#   --reapprove : 사전 판정 거부·worktree 없음·인자 조합 거부는 exit 1(run-state·체크포인트·작업 트리·재승인 기록 불변 — status 는 DONE 그대로),
#                 승인 지문이 이미 유효하면 exit 0(모델 호출 0회, run-state 불변). 재승인 기록 저장·review RUNNING 전이 실패도 exit 1(status DONE 그대로).
#                 통과하면 위 상태 전이대로 review 부터 진행한다.
#
# 자동 복구 금지: 여기서 허용하는 자동 루프는 성공 조건이 기계적으로 명확한
# 두 가지뿐이다 — (리뷰 이슈 → 수정자 → 재리뷰), (테스트 실패 → 워커 1회 수정 →
# 재리뷰 → 재테스트). 리뷰 전 프로젝트 빠른 검사의 (규칙 위반 → 워커 수정 → 재검사 → 리뷰)는 두 번째 형태와 같고
# 같은 한도(MAX_TEST_RETRIES)를 따로 센다(실행 오류는 이 루프에 넣지 않는다). unit 단계의 (targeted test 실패 → unit 범위 수정 → 재테스트)는 두 번째 형태와
# 같고 같은 한도(MAX_TEST_RETRIES)를 쓴다. Unit 정적 검사 위반은 그 unit 수정 턴에, 위험도별 검증 위반은 verify 의 워커 수정에 실려 간다 — 둘 다 새 루프·새 한도가 아니다.
# "무슨 뜻인지 모르겠다", "둘 중 골라야 한다", "같은 이슈가
# 반복된다"는 추가 추론 없이 즉시 사람에게 반환한다. 여기에 더 똑똑한 복구를
# 추가하지 마라 — 이 스킬의 목적을 거꾸로 훼손한다.
# =============================================================
set -euo pipefail
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 공용 버전이면 로더가 모듈을 실행하기 전에 버전 전체를 manifest 와 대조한다. 그 검증을 하는 모듈 셋은 읽기 전에 해시부터 본다.
if [ -e "$SKILL_DIR/release-manifest.json" ] || [ -L "$SKILL_DIR/release-manifest.json" ]; then
  for _entry_module in paths runtime-artifact release; do
    _entry_module="$SKILL_DIR/scripts/lib/$_entry_module.sh"
    jq -e --arg p "${_entry_module#"$SKILL_DIR"/}" --arg sha "$({ sha256sum "$_entry_module" || shasum -a 256 "$_entry_module"; } 2>/dev/null | cut -c1-64)" \
      'any(.files[]; .path == $p and .sha256 == $sha)' "$SKILL_DIR/release-manifest.json" >/dev/null 2>&1 \
      || { echo "[FAIL] RUNTIME_VERSION_INVALID: manifest: $_entry_module 이 없거나 release-manifest.json 의 해시와 다르다 (런타임 $SKILL_DIR) — 설치된 버전이 손상됐다. 아무것도 쓰지 않았고 다른 버전으로 대신하지 않는다" >&2; exit 1; }
    source "$_entry_module"
  done
  unset _entry_module
  release_entry_verify "$SKILL_DIR"
fi
source "$SKILL_DIR/scripts/lib/bootstrap.sh"
SKILL_DIR="$FEATURE_SKILL_DIR"
if [ "$FEATURE_LAYOUT" = shared ]; then ROOT="$PROJECT_ROOT"; else ROOT="$(git rev-parse --show-toplevel)"; fi
LAUNCH_ROOT="$ROOT"   # 이 실행을 띄운 저장소 루트 — native 자동 재개가 같은 위치에서 같은 피처를 다시 연다
# 메인 세션의 훅 설정과 자동 재개 색인이 있는 원본. 프로젝트 사본은 실행을 띄운 루트를 원본으로 본다.
if [ "$FEATURE_LAYOUT" = shared ]; then LAUNCH_ORIGIN="$FEATURE_ORIGIN_ROOT"; else LAUNCH_ORIGIN="$LAUNCH_ROOT"; fi
# 이 실행이 받은(러너가 아래에서 export 로 바꾸기 전의) 환경 — 자동 재개는 수동 재실행과 같은 환경으로 러너를 띄워야 한다(러너 사본의 FEATURE_PROJECT_ROOT 등, 호출 스택의 임시 대입 RUN_TAG 등은 이름 목록 밖이라 지운다).
LAUNCH_ENV_NAMES_JSON="$(compgen -e | jq -Rsc 'split("\n") | map(select(. != ""))')"
LAUNCH_ENV_JSON="$(jq -cn --arg pr "${FEATURE_PROJECT_ROOT-}" --arg prs "${FEATURE_PROJECT_ROOT+1}" --arg lt "${FEATURE_LIVE_TEE-}" --arg lts "${FEATURE_LIVE_TEE+1}" \
  --arg dp "${FEATURE_NATIVE_DEFER_PRINT-}" --arg dps "${FEATURE_NATIVE_DEFER_PRINT+1}" --arg cf "${CONTRACT_FEATURE_ID-}" --arg cfs "${CONTRACT_FEATURE_ID+1}" \
  '{FEATURE_PROJECT_ROOT:(if $prs=="1" then $pr else null end), FEATURE_LIVE_TEE:(if $lts=="1" then $lt else null end),
    FEATURE_NATIVE_DEFER_PRINT:(if $dps=="1" then $dp else null end), CONTRACT_FEATURE_ID:(if $cfs=="1" then $cf else null end)}')"

# ---------- [Added: GOAL-44] 참조 문서(references/) — SKILL.md 가 분기 직전에 읽으라고 가리키는 상세 지침 ----------
# SKILL.md 는 압축 뒤에도 남는 짧은 진입 문서이고 상세 절차·계약 원문은 references/ 에 있다. 하나라도 없으면 오케스트레이터가 이전 세션 기억이나
# 요약만으로 진행하게 되므로, 어떤 단계(부트스트랩·finalize 포함)도 시작하기 전에 거부한다. 목록은 버전 조립(lib/release.sh)이 SKILL.md 에서 뽑아 검사하는 것과 같아야 한다
# (tests/install-smoke.sh 가 SKILL.md 언급 = references/ 실제 파일 = 이 목록을 대조한다).
SKILL_REFERENCE_FILES="phase0-design.md impl-docs.md exit-states-resume.md done-finalize.md pipeline-contracts.md native-agent.md codex-app-server.md pitfalls.md"
missing_refs=""
for ref_name in $SKILL_REFERENCE_FILES; do
  [ -s "$SKILL_DIR/references/$ref_name" ] || missing_refs="$missing_refs references/$ref_name"
done
if [ -n "$missing_refs" ]; then
  echo "[FAIL] 필수 참조 문서 누락:$missing_refs (위치: $SKILL_DIR) — SKILL.md 가 분기 직전에 읽도록 지시하는 상세 지침이 없다. 이전 세션 기억이나 SKILL.md 요약만으로 진행하지 말고, 문서를 되돌린 뒤 재실행하라. $(runtime_repair_hint)" >&2
  exit 1
fi
# 종료 상태 → 오케스트레이터가 다음 행동 전에 읽을 참조 문서(절대 경로). 압축·재개 뒤에도 러너 출력만 보면 어느 파일을 읽을지 알 수 있다.
skill_reference_for() { # status reason
  case "$1:$2" in
    NEED_DOCS:DESIGN_MISSING) echo phase0-design.md;;
    NEED_DOCS:DECISION_INPUT_INVALID) echo exit-states-resume.md;;
    # 구현 문서 분기는 impl-docs.md 가 "Phase 0 3번(conventions 재대조)·4번(material decision 확인 세 가지)" 을 절차로 참조한다 —
    # 그 원문은 phase0-design.md 에만 있으므로 함께 안내한다(impl-docs.md 만 읽으면 컨벤션 대조 절차 없이 문서를 쓰게 된다).
    NEED_DOCS:*) echo "impl-docs.md phase0-design.md";;
    NEED_USER:WORKER_SESSION_*) echo "pipeline-contracts.md exit-states-resume.md";;
    NEED_USER:NATIVE_*|NATIVE_AGENT_REQUIRED:*) echo "native-agent.md";;
    NEED_USER:*) echo exit-states-resume.md;;
    DONE:*|FINALIZE:*|USER_ACCEPTED_UNAPPROVED:*|APPLY_UNAPPROVED:*) echo done-finalize.md;;
    # Codex 역할이 App Server backend 로 도는 설정이면 그 중단 코드(CODEX_TURN_* · CODEX_APP_SERVER_* · SESSION_BACKEND_MISMATCH)의 절차 문서도 함께 안내한다 —
    # 이 코드들은 하위 루프의 exit 1 로 올라와 ENV_ERROR 로 보인다. "원인 확인 후 재실행" 만으로는 불명 turn 의 확인·정리 절차를 알 수 없다.
    ENV_ERROR:*) if codex_app_server_configured; then echo "exit-states-resume.md codex-app-server.md"; else echo exit-states-resume.md; fi;;
  esac
}
codex_app_server_configured() { # 어느 역할이든 Codex App Server backend 로 라우팅돼 있는가(로더를 읽기 전이면 아니오)
  local r
  declare -F role_backend >/dev/null || return 1
  for r in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do [ "$(role_backend "$r" 2>/dev/null)" != codex_app_server ] || return 0; done
  return 1
}
skill_reference_section() { # file marker — "<from>\t<to>\t<제목 줄>"(펜스 밖 ##·### 제목 중 marker 를 담은 것이 정확히 하나일 때만, 아니면 반환 1)
  awk -v m="$2" '
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence || !/^#+[ \t]/ { next }
    { level = match($0, /[^#]/) - 1 }
    from && !to && level <= flevel { to = NR - 1 }
    (level == 2 || level == 3) && index($0, m) { n++; from = NR; flevel = level; head = $0 }
    END { if (n != 1) exit 1; printf "%d\t%d\t%s\n", from, (to ? to : NR), head }
  ' "$1"
}
# 세 번째 인자(native-agent.md 절 범위): 0 범위 없음, 1 절 범위, 2 정상 PREPARED — 절 범위 + 출력된 dispatch 를 그대로 수행하고 파일은 다른 state·경고·거부 때만 읽는다는 문구.
# 출력한 줄은 FEATURE_LAST_REFERENCE 에 남는다 — 종료 결과 블록(feature_result_block)이 같은 줄을 싣는다.
FEATURE_LAST_REFERENCE=""
skill_reference_hint() { # status reason [native-range 0|1|2] — 한 줄 출력(없으면 무출력)
  local names name marker range from to head item items="" ranged="" lead
  FEATURE_LAST_REFERENCE=""
  names="$(skill_reference_for "$1" "${2:-}")"
  [ -n "$names" ] || return 0
  for name in $names; do
    case "$1:$name" in
      NEED_USER:exit-states-resume.md|NEED_DOCS:exit-states-resume.md|NEED_USER:native-agent.md) marker="\`${2:-}\`";;
      ENV_ERROR:exit-states-resume.md) marker='`ENV_ERROR`';;
      NEED_USER:pipeline-contracts.md) marker='(worker stage)';;
      NATIVE_AGENT_REQUIRED:native-agent.md) if [ "${3:-0}" != 0 ]; then marker='`NATIVE_AGENT_REQUIRED`'; else marker=""; fi;;
      *) marker="";;
    esac
    item="$SKILL_DIR/references/$name"
    if [ -n "$marker" ] && range="$(skill_reference_section "$item" "$marker")"; then
      IFS=$'\t' read -r from to head <<< "$range"
      item="$item:L$from-L$to ($head; Read offset=$from limit=$((to - from + 1)))"
      ranged=" — 줄 범위가 있는 항목은 그 절 전체를 읽고, 절이 가리키는 다른 절·파일도 읽는다"
    fi
    items="$items${items:+ , }$item"
  done
  lead="다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시)"
  [ "$1:${3:-0}" != NATIVE_AGENT_REQUIRED:2 ] || lead="위에 출력된 dispatch 를 그대로 한 번 수행한다 — 이 파일은 다른 state·경고·거부 때만 읽는다"
  FEATURE_LAST_REFERENCE="[SKILL REFERENCE] $1${2:+($2)} — $lead: $items$ranged$(conventions_read_hint "$1")"
  if contract_plan_return "$1" "${2:-}"; then FEATURE_LAST_REFERENCE="$FEATURE_LAST_REFERENCE || $(contract_plan_hint)"; fi
  if contract_evidence_return "$1" "${2:-}"; then FEATURE_LAST_REFERENCE="$FEATURE_LAST_REFERENCE || $(contract_evidence_hint)"; fi
  echo "$FEATURE_LAST_REFERENCE"
}
# 문서를 쓰거나 고칠 수 있는 반환(NEED_DOCS 전부, NEED_USER 의 문서 동기화)에는 worktree conventions.md 의 경로를 같은 줄에 싣는다.
# 러너는 conventions.md 본문을 출력하지 않는다 — 오케스트레이터는 러너를 백그라운드 로그로 돌리거나 출력을 head/grep 으로 줄여 읽고
# (실제 실행에서 출력 끝 본문 블록을 한 번도 읽지 않은 채 문서를 써 컨벤션 위반 구조가 REQUIRED 로 확정된 적이 있다), SKILL.md 는 어차피 파일을 Read 로 다시 읽게 한다.
# 그때 살아남는 것은 이 [SKILL REFERENCE] 한 줄이다. 그래서 본문이 아니라 "파일을 Read 도구로 직접 읽으라" 는 지시와 경로만 이 줄에 둔다.
conventions_read_hint() { # status — 한 줄에 이어 붙일 문구(해당 없으면 무출력)
  case "$1" in NEED_DOCS|NEED_USER) ;; *) return 0;; esac
  [ -n "${CONVENTIONS_FILE:-}" ] && [ -f "$CONVENTIONS_FILE" ] || return 0
  printf ' || [CONVENTIONS] 설계·구현 문서를 쓰거나 고치기 전에 이 파일을 Read 도구로 처음부터 끝까지 직접 읽고 규칙별로 대조한다(세션 기억·이전에 읽은 내용·절 번호 나열로 대신하지 않는다): %s' "$CONVENTIONS_FILE"
}
# 구현 계약을 쓰거나 고치는 반환인가 — 여기서만 계약 작성 계획을 새로 만들어 같은 줄에 경로와 요약을 싣는다. 계획 본문은 출력·프롬프트에 넣지 않는다.
contract_plan_return() { # status reason
  case "$1:$2" in
    NEED_DOCS:IMPL_DOCS_MISSING|NEED_DOCS:CONTRACT_DRAFT_INVALID|NEED_DOCS:CONTRACT_INVALID) return 0;;
    NEED_USER:UNDECIDED|NEED_USER:REVIEW_DOC_GAP|NEED_USER:DOC_GAP_*|NEED_USER:DESIGNER_CANDIDATE_REJECTED|NEED_USER:CONTRACT_PREFLIGHT_ERROR) return 0;;
    NEED_USER:ASK_USER|NEED_USER:DEADLOCK|NEED_USER:MAX_ROUNDS) [ "${STAGE:-}" = impl ];;
    *) return 1;;
  esac
}
# 계약 변경 영향 근거는 계약 작성 계획과 같은 반환에 싣는다. 계약이 아직 없는 DESIGN_MISSING 에서는 작성자가 용어 파일을 써 둔 때만이다.
contract_evidence_return() { # status reason
  case "$1:$2" in NEED_DOCS:DESIGN_MISSING) [ -f "$WORK_DIR/contract-evidence.terms" ];; *) contract_plan_return "$1" "$2";; esac
}
contract_evidence_hint() { # "[CONTRACT EVIDENCE] <절대 경로> — <요약>" 또는 unavailable 과 사유 — 실패해도 0(호출자의 종료 코드·사유는 그대로다)
  local summary
  CONTRACT_EVIDENCE_ERROR=""
  if contract_evidence_prepare && summary="$(contract_evidence_summary)"; then
    printf '[CONTRACT EVIDENCE] %s — %s' "$(pwd -P)/$CONTRACT_EVIDENCE_FILE" "$summary"
  else
    printf '[CONTRACT EVIDENCE] unavailable: %s' "$(tr '\n' ' ' <<< "${CONTRACT_EVIDENCE_ERROR:-원인 불명}" | sed 's/ *$//')"
  fi
}
contract_plan_hint() { # "[CONTRACT PLAN] <절대 경로> — <요약>" 또는 unavailable 과 사유 — 실패해도 0(호출자의 종료 코드·사유는 그대로다)
  local summary
  CHECK_PLAN_ERROR=""
  if contract_plan_prepare && summary="$(contract_plan_summary)"; then
    printf '[CONTRACT PLAN] %s — %s' "$(pwd -P)/$CONTRACT_PLAN_FILE" "$summary"
  else
    printf '[CONTRACT PLAN] unavailable: %s' "$(tr '\n' ' ' <<< "${CHECK_PLAN_ERROR:-원인 불명}" | sed 's/ *$//')"
  fi
}
# 실행을 끝내는 모든 종료(env_error·stop_need_*·exit 42·DONE·사용자 수용·finalize·미승인 반영·재승인 거부·예기치 않은 종료)의 마지막 출력:
# [FEATURE-RESULT v1] 블록(scripts/native-envelope.sh result)과 같은 필드의 <WORK_DIR>/last-result.json. 한 실행에 한 번만 낸다.
# dispatch 블록은 exit 42 이고 요청이 PREPARED 일 때만 싣는다. 읽기 전용 모드·인자 오류는 부르지 않는다(--apply-unapproved --plan 은 블록만 내고 last-result.json 을 쓰지 않는다). 실패해도 종료 코드·상태는 바꾸지 않는다.
FEATURE_RESULT_PRINTED=""
# 사슬 복구 판정(DES-003). 복구 정지 직전에 호출자가 채우고, 결과 블록이 recovery 로 싣는다 — 비었으면 last-result.json 의 키는 종전 그대로다.
FEATURE_RESULT_RECOVERY=""
recovery_verdict_json() { # generation|'' unit|'' phase attempt verdict reason test_executed test_result|'' [evidence…]
  local head=("$@"); shift 8
  jq -nc --arg g "${head[0]}" --arg u "${head[1]}" --arg p "${head[2]}" --arg a "${head[3]}" --arg v "${head[4]}" --arg r "${head[5]}" --argjson e "${head[6]}" --arg t "${head[7]}" --arg now "$(date '+%FT%T%z')" '
    def nn: if . == "" then null else . end;
    {version:1, generation:($g|nn), unit:($u|nn), phase:$p, attempt:$a, verdict:$v, reason:$r, evidence:$ARGS.positional, test_executed:$e, test_result:($t|nn),
     next_action:({REUSE_ELIGIBLE:"continue", REVALIDATED_PASS:"continue", RERUN_REQUIRED:"rerun", RETRY_CHECK:"retry-check", REPLAN_REQUIRED:"replan", BLOCKED_UNSAFE:"resolve-unsafe"}[$v]),
     model_call_allowed:($v == "RERUN_REQUIRED"), recorded_at:$now}' --args "$@"
}
recovery_guard_publish() { # verdict reason [evidence…] — 세대를 검증하기 전이거나 한 unit 의 일이 아닌 정지: 결과에만 싣고 recovery/ 아래에는 아무것도 쓰지 않는다
  local active="$WORK_DIR/recovery/active.json" generation=""
  if [ -f "$active" ] && [ ! -L "$active" ]; then
    generation="$(jq -rs 'select(length == 1) | .[0] | objects | .approval_id | strings | select(test("^[0-9a-f]{64}$"))' "$active" 2>/dev/null)" || generation=""
  fi
  FEATURE_RESULT_RECOVERY="$(recovery_verdict_json "$generation" "" initial none "$1" "$2" false "" "${@:3}")" || FEATURE_RESULT_RECOVERY=""
}
feature_result_block() { # exit_code status reason detail
  [ -z "$FEATURE_RESULT_PRINTED" ] || return 0
  FEATURE_RESULT_PRINTED=1
  local req="" dispatch="" warn=false wt live json recovery
  if [ "$1" = 42 ] && declare -F native_request_file >/dev/null; then
    req="$(native_request_file 2>/dev/null)" || req=""
    if [ -n "$req" ] && [ "$(jq -r '.state' "$req" 2>/dev/null)" = PREPARED ]; then
      dispatch="$(bash "$SKILL_DIR/scripts/native-envelope.sh" dispatch "$req" 2>/dev/null)" || dispatch=""
      [ -z "$(jq -r '.agent_definition_written // empty' "$req" 2>/dev/null)" ] || warn=true
    fi
  fi
  # 선언하는 worktree 와 last-result.json 저장 위치는 같다. 피처 worktree 가 아직 있으면 그 worktree, finalize 정리로 사라졌으면 finalize 를 실행한 원본(archive 가 있는 곳).
  wt="${FEATURE_ROOT:-}"; [ -n "$wt" ] && [ -d "$wt/$WORK_DIR" ] || wt="$(pwd -P)"
  live="$wt/$WORK_DIR/live.log"; [ -f "$live" ] || live=""
  recovery="$(jq -cse 'select(length == 1) | .[0] | objects' <<< "${FEATURE_RESULT_RECOVERY:-}" 2>/dev/null)" || recovery=null
  json="$(jq -n --argjson recovery "$recovery" --argjson rc "$1" --arg s "${2:-}" --arg r "${3:-}" --arg d "${4:-}" --arg wt "$wt" --arg live "$live" --arg ref "$FEATURE_LAST_REFERENCE" \
      --arg disp "$dispatch" --argjson warn "$warn" --arg sid "${CLAUDE_CODE_SESSION_ID:-}" \
    '{version:1, finished_at:now, session_id:(if $sid=="" then null else $sid end), exit_code:$rc, status:$s, reason:(if $r=="" then null else $r end), detail:(if $d=="" then null else $d end), worktree:$wt,
      live_log:(if $live=="" then null else $live end), skill_reference:(if $ref=="" then [] else [$ref] end),
      dispatch:(if $disp=="" then null else $disp end), dispatch_warning:$warn} + (if $recovery == null then {} else {recovery:$recovery} end)')" || return 0
  # 읽기 전용 계획(--apply-unapproved --plan)은 블록을 출력만 한다 — 영속 상태(last-result.json)를 바꾸지 않는다
  if [ -d "$wt/$WORK_DIR" ] && [ "${FEATURE_RESULT_NO_PERSIST:-0}" != 1 ]; then
    { printf '%s\n' "$json" > "$wt/$WORK_DIR/last-result.json.tmp" && mv "$wt/$WORK_DIR/last-result.json.tmp" "$wt/$WORK_DIR/last-result.json"; } 2>/dev/null || true
  fi
  printf '%s\n' "$json" | bash "$SKILL_DIR/scripts/native-envelope.sh" result /dev/stdin || true
}

# ---------- 인자 ----------
NEW=0; ARCHIVE_AS=""; BRANCH=""; WORKTREE=""; FEATURE_ID=""; FINALIZE=0; NEW_REVIEW_ATTEMPT=0; CONTRACT_IMPACT=0; REAPPROVE=0; REVIEW_RESOLUTION_INPUT=""; CONTRACT_READONLY=""; REPLACE_DRAFT=0; DRAFT_FROM_CANDIDATE=""; RECORD_DECISION_INPUT=""
APPLY_UNAPPROVED=0; APPLY_PLAN=0; ACCEPT_MERGE=""; RESOLVE_CONFLICTS=""; FINALIZE_DIAGNOSE=0; DIAGNOSE_ARCHIVE=""; COST_REPORT=0; COST_REPORT_JSON=0; CONTRACT_CHANGE_APPLY=""; SUPERSEDE_DOC_GAP=0; SUPERSEDE_DOC_GAP_TARGET=""; CONTRACT_CHANGE_HOLD=0; CONTRACT_CHANGE_RESTORE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --new) NEW=1;;
    --archive-as) ARCHIVE_AS="$2"; shift;;
    --branch) BRANCH="$2"; shift;;
    --worktree) WORKTREE="$2"; shift;;
    --feature) FEATURE_ID="$2"; shift;;
    --finalize) FINALIZE=1;;
    --new-review-attempt) NEW_REVIEW_ATTEMPT=1;;
    --contract-impact) CONTRACT_IMPACT=1;;
    --runner-approval) ;; # The main-session hook leaves the exact token for the runner.
    --supersede-doc-gap)
      printf '%s' "${2:-}" | grep -qE '^[^:[:space:]]+:[^:[:space:]]+:[0-9a-f]{64}$' || { echo "[FAIL] --supersede-doc-gap 은 닫을 체크포인트 하나(<피처 id>:<gap event_id>:<체크포인트 sha256> — --contract-impact 가 보여 준다)를 받는다: '${2:-}'" >&2; exit 1; }
      SUPERSEDE_DOC_GAP=1; SUPERSEDE_DOC_GAP_TARGET="$2"; shift;;
    --contract-change-hold) CONTRACT_CHANGE_HOLD=1;;
    --contract-change-restore)
      [ -n "${2:-}" ] || { echo "[FAIL] --contract-change-restore 는 --contract-change-hold 결과가 보인 보관본 디렉터리(contract-change/held/<시각>)를 받는다" >&2; exit 1; }
      CONTRACT_CHANGE_RESTORE="$2"; shift;;
    --contract-change-apply)
      printf '%s' "${2:-}" | grep -qE '^[0-9a-f]{64}$' || { echo "[FAIL] --contract-change-apply 는 일반 실행·--contract-impact 가 보여 준 계획 ID(sha256 64자) 전체를 받는다: '${2:-}'" >&2; exit 1; }
      CONTRACT_CHANGE_APPLY="$2"; shift;;
    --cost-report) COST_REPORT=1;;
    --json) COST_REPORT_JSON=1;;
    --reapprove) REAPPROVE=1;;
    --apply-unapproved) APPLY_UNAPPROVED=1;;
    --finalize-diagnose) FINALIZE_DIAGNOSE=1;;
    --archive-dir) DIAGNOSE_ARCHIVE="${2:-}"; shift;;
    --plan) APPLY_PLAN=1;;
    --accept-merge) ACCEPT_MERGE="${2:-}"; shift;;
    --resolve-conflict) RESOLVE_CONFLICTS="$RESOLVE_CONFLICTS${2:-}"$'\n'; shift;;
    --contract-draft|--contract-show)
      [ -z "$CONTRACT_READONLY" ] || { echo "[FAIL] --contract-draft 와 --contract-show 는 함께 쓸 수 없다" >&2; exit 1; }
      CONTRACT_READONLY="${1#--contract-}";;
    --replace-draft) REPLACE_DRAFT=1;;
    --from-candidate)
      [ -n "${2:-}" ] || { echo "[FAIL] --from-candidate 뒤에 디자이너 candidate 경로가 필요하다" >&2; exit 1; }
      DRAFT_FROM_CANDIDATE="$2"; shift;;
    --review-resolution)
      # worktree 로 옮겨 가기 전의 현재 디렉터리 기준 경로를 절대 경로로 고정한다
      [ -f "${2:-}" ] || { echo "[FAIL] --review-resolution 의 결정 파일이 없다: ${2:-}" >&2; exit 1; }
      REVIEW_RESOLUTION_INPUT="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"; shift;;
    --record-decision)
      [ -f "${2:-}" ] || { echo "[FAIL] --record-decision 의 입력 파일이 없다: ${2:-}" >&2; exit 1; }
      RECORD_DECISION_INPUT="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"; shift;;
    *) echo "[FAIL] 알 수 없는 인자: $1" >&2; exit 1;;
  esac
  shift
done
# --contract-impact --json: stdout 에는 계획 JSON 하나만 낸다 — 나머지 출력(부트스트랩·로그)은 stderr 로 돌리고 계획은 원래 stdout(fd 3)으로 낸다
if [ "$CONTRACT_IMPACT" = 1 ] && [ "$COST_REPORT_JSON" = 1 ]; then exec 3>&1 1>&2; fi
# native 자동 재개 인자 — 수동 재실행과 같은 피처·브랜치·worktree 를 연다. worktree 는 지금 디렉터리 기준으로 고정한다(재개는 LAUNCH_ROOT 에서 뜬다).
resume_worktree="$WORKTREE"
[ -z "$resume_worktree" ] || [ "${resume_worktree#/}" != "$resume_worktree" ] || resume_worktree="$PWD/$resume_worktree"
RESUME_ARGV_JSON="$(jq -cn --arg f "$FEATURE_ID" --arg b "$BRANCH" --arg w "$resume_worktree" \
  '(if $f == "" then [] else ["--feature", $f] end) + (if $b == "" then [] else ["--branch", $b] end) + (if $w == "" then [] else ["--worktree", $w] end)')"

# ---------- 공용 배치: 이 실행이 열 작업 트리를 어느 모드든 쓰기 전에 확정한 원본과 대조한다 ----------
if [ "$FEATURE_LAYOUT" = shared ]; then
  WORKTREE="$resume_worktree"
  cd "$ROOT"
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  target_tree="$WORKTREE"
  [ -n "$target_tree" ] || [ -z "$FEATURE_ID" ] || target_tree="$(feature_worktree_path "$FEATURE_ID" "$(feature_main_root)")"
  if [ -n "$target_tree" ] && [ -d "$target_tree" ]; then
    feature_paths_same_repository "$target_tree"
    feature_paths_check_feature_record "$target_tree"
  fi
fi

# ---------- 런타임 결속: 이 실행이 여는 피처가 이 버전의 것인지 어느 모드든 쓰기 전에 본다 (결속을 만드는 것은 아래 worktree 확정 뒤 한 곳이다) ----------
binding_target="${resume_worktree:-$ROOT}"
archive_root="$ROOT"; [ "$FEATURE_LAYOUT" != shared ] || archive_root="$FEATURE_ORIGIN_ROOT"   # finalize archive 는 공용 배치에서는 원본의 WORK_DIR 아래, 프로젝트 사본에서는 종전대로 실행 루트 아래다
if [ -z "$resume_worktree" ] && [ -n "$FEATURE_ID" ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  binding_target="$(feature_worktree_path "$FEATURE_ID" "$(feature_main_root)")"
fi
if [ -d "$binding_target" ]; then
  # 재결속이 끝나기 전에는 어느 모드도 시작하지 않는다 — 결속이 이미 이 버전으로 바뀌었어도 나머지 단계는 재결속 명령만 끝낸다
  ! binding_rebind_pending "$binding_target" || { binding_rebind_incomplete_message; exit 1; }
  binding_require "$binding_target" || exit 1
elif [ -n "$FEATURE_ID" ] && [ "$FINALIZE$APPLY_UNAPPROVED$FINALIZE_DIAGNOSE$COST_REPORT" != 0000 ]; then   # worktree 를 정리한 피처 — 그 모드가 읽는 archive 의 결속
  binding_target="$DIAGNOSE_ARCHIVE"
  if [ -z "$binding_target" ] && binding_target="$(feature_finalize_latest_record "$archive_root" "$FEATURE_ID")"; then binding_target="$(dirname "$binding_target")"; fi
  [ ! -d "$binding_target" ] || binding_require "$binding_target" || exit 1
fi

# ---------- --record-decision: 인자 조합 검사 ----------
if [ -n "$RECORD_DECISION_INPUT" ]; then
  [ "$NEW$FINALIZE$CONTRACT_IMPACT$REAPPROVE$NEW_REVIEW_ATTEMPT$APPLY_UNAPPROVED$APPLY_PLAN$FINALIZE_DIAGNOSE$COST_REPORT$COST_REPORT_JSON" = 0000000000 ] \
    && [ -z "$ARCHIVE_AS$REVIEW_RESOLUTION_INPUT$CONTRACT_READONLY$ACCEPT_MERGE$RESOLVE_CONFLICTS$DIAGNOSE_ARCHIVE" ] \
    || { echo "[FAIL] --record-decision 은 사용자 답만 기록하는 모드다 — 다른 동작 옵션과 함께 쓸 수 없다(--feature·--branch·--worktree 만 함께 쓴다)" >&2; exit 1; }
fi

# ---------- --contract-change-apply: 승인된 계약 변경 계획의 적용 — 인자 조합 검사 ----------
if [ -n "$CONTRACT_CHANGE_APPLY$CONTRACT_CHANGE_RESTORE" ] || [ "$SUPERSEDE_DOC_GAP" = 1 ] || [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then
  [ $(( (${#CONTRACT_CHANGE_APPLY} > 0) + SUPERSEDE_DOC_GAP + CONTRACT_CHANGE_HOLD + (${#CONTRACT_CHANGE_RESTORE} > 0) )) = 1 ] \
    || { echo "[FAIL] --contract-change-apply · --supersede-doc-gap · --contract-change-hold · --contract-change-restore 는 함께 쓸 수 없다" >&2; exit 1; }
  [ "$NEW$FINALIZE$CONTRACT_IMPACT$REAPPROVE$NEW_REVIEW_ATTEMPT$APPLY_UNAPPROVED$APPLY_PLAN$FINALIZE_DIAGNOSE$COST_REPORT$COST_REPORT_JSON" = 0000000000 ] \
    && [ -z "$ARCHIVE_AS$REVIEW_RESOLUTION_INPUT$CONTRACT_READONLY$ACCEPT_MERGE$RESOLVE_CONFLICTS$DIAGNOSE_ARCHIVE$RECORD_DECISION_INPUT" ] \
    || { echo "[FAIL] --contract-change-apply·--supersede-doc-gap·--contract-change-hold·--contract-change-restore 는 상태 전이 하나만 하는 모드다 — 다른 동작 옵션과 함께 쓸 수 없다(--feature·--branch·--worktree 만 함께 쓴다)" >&2; exit 1; }
fi

# ---------- --reapprove: 인자 조합 검사 (worktree·로그·run-state 어느 것도 만들거나 바꾸기 전) ----------
if [ "$REAPPROVE" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --reapprove 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --reapprove 는 --new / --finalize / --contract-impact / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
fi

# ---------- --apply-unapproved: 사용자 수용(USER_ACCEPTED_UNAPPROVED) 결과의 원본 반영 — 인자 조합 검사 ----------
if [ "$APPLY_UNAPPROVED" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --apply-unapproved 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ -z "$CONTRACT_READONLY" ] \
    || { echo "[FAIL] --apply-unapproved 는 --new / --finalize / --contract-impact / --reapprove / --new-review-attempt / --review-resolution / --contract-draft·show 와 함께 쓸 수 없다" >&2; exit 1; }
  [ -z "$ACCEPT_MERGE" ] || printf '%s' "$ACCEPT_MERGE" | grep -qE '^[0-9a-f]{40,64}$' || { echo "[FAIL] --accept-merge 는 --plan 이 보여 준 merge tree 해시 전체여야 한다: '$ACCEPT_MERGE'" >&2; exit 1; }
elif [ "$APPLY_PLAN" = 1 ] || [ -n "$RESOLVE_CONFLICTS" ]; then
  echo "[FAIL] --plan·--resolve-conflict 는 --apply-unapproved 와 함께만 쓴다" >&2; exit 1
elif [ -n "$ACCEPT_MERGE" ]; then
  [ "$FINALIZE" = 1 ] || { echo "[FAIL] --accept-merge 는 --finalize 또는 --apply-unapproved 와 함께만 쓴다" >&2; exit 1; }
  printf '%s' "$ACCEPT_MERGE" | grep -qE '^[0-9a-f]{40,64}$' || { echo "[FAIL] --accept-merge 는 finalize 가 보여 준 merge tree 해시 전체여야 한다: '$ACCEPT_MERGE'" >&2; exit 1; }
fi

if [ -n "$REVIEW_RESOLUTION_INPUT" ]; then
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --review-resolution 은 --new / --finalize / --contract-impact / --reapprove / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
fi

# ---------- --contract-draft / --contract-show: 정본의 TOON 초안·출력 (읽기 전용 모드 — 모델 0회) ----------
# --contract-impact 처럼 기존 worktree 만 찾는다 — 부트스트랩·러너 락·run-state·live.log·live 뷰어를 거치지 않는다.
#   --contract-draft : 정본을 encode 해 contract-draft.toon 에, 그 sha 를 contract-draft.base 에 쓴다(초안이 이미 있으면 덮지 않는다). 수용은 다음 일반 실행(G1)이 한다.
#   --contract-show  : 정본을 TOON 으로 stdout 에 낸다(정본·state 불변).
{ [ "$REPLACE_DRAFT" = 0 ] && [ -z "$DRAFT_FROM_CANDIDATE" ]; } || [ "$CONTRACT_READONLY" = draft ] \
  || { echo "[FAIL] --replace-draft 와 --from-candidate 는 --contract-draft 와 함께 쓴다" >&2; exit 1; }
if [ -n "$CONTRACT_READONLY" ]; then
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$REAPPROVE" = 0 ] && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --contract-$CONTRACT_READONLY 는 읽기 전용 모드다 — --new / --finalize / --contract-impact / --reapprove / --review-resolution / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
  if [ -n "$FEATURE_ID" ]; then
    source "$SKILL_DIR/scripts/feature-worktree.sh"
    feature_worktree_locate_readonly "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] --contract-$CONTRACT_READONLY: 기존 피처 worktree 를 확인하지 못함 (--feature $FEATURE_ID)" >&2; exit 1; }
    cd "$FEATURE_ROOT"
  elif [ -n "$WORKTREE" ]; then
    cd "$WORKTREE" 2>/dev/null && cd "$(git rev-parse --show-toplevel)" \
      || { echo "[FAIL] --contract-$CONTRACT_READONLY: 피처 worktree 가 없다($WORKTREE) — 읽기 전용 모드는 worktree 를 만들지 않는다" >&2; exit 1; }
  else
    cd "$ROOT"
  fi
  [ -f "$CONTRACT_FILE" ] || { echo "[FAIL] 정본이 없다($(pwd -P)/$CONTRACT_FILE) — 최초 초안은 $(pwd -P)/$CONTRACT_REQUEST_TXT(사용자 요구 원문)와 $(pwd -P)/$CONTRACT_DRAFT(템플릿 $SKILL_DIR/templates/feature-contract.toon 형식, stage DESIGN)를 직접 쓴 뒤 일반 실행으로 수용한다" >&2; exit 1; }
  if [ "$CONTRACT_READONLY" = show ]; then
    feature_contract encode "$CONTRACT_FILE" || { echo "[FAIL] 정본을 TOON 으로 바꾸지 못함: $(pwd -P)/$CONTRACT_FILE" >&2; exit 1; }
    exit 0
  fi
  source "$SKILL_DIR/scripts/fast-check.sh"
  if [ -n "$DRAFT_FROM_CANDIDATE" ]; then
    # 디자이너 candidate 는 그것이 고친 정본 위에서만 초안이 된다 — 거부 기록의 기준 sha·candidate sha 와 지금 파일을 대조한다
    draft_rejection="${DRAFT_FROM_CANDIDATE%.toon}.rejection.json"
    case "$DRAFT_FROM_CANDIDATE" in *..*) false;; "$WORK_DIR"/reviews/designer-candidate-*.toon|"$(pwd -P)/$WORK_DIR"/reviews/designer-candidate-*.toon) [ -f "$DRAFT_FROM_CANDIDATE" ] && [ ! -L "$DRAFT_FROM_CANDIDATE" ];; *) false;; esac \
      || { echo "[FAIL] --from-candidate 는 $WORK_DIR/reviews/designer-candidate-*.toon 만 받는다: $DRAFT_FROM_CANDIDATE" >&2; exit 1; }
    # 범위 변경만 오케스트레이터가 승인받아 쓸 수 있다 — 요구 절 수정·preflight 위반·형식 오류로 거부된 candidate 는 디자이너가 다시 고친다
    jq -e '[.diagnostics[] | select(.stale != true) | .rule] | length > 0 and all(. == "OWNERSHIP_SCOPE_CHANGED")' "$draft_rejection" > /dev/null 2>&1 \
      || { echo "[FAIL] 이 candidate 는 범위 변경만으로 거부된 것이 아니다($draft_rejection) — 초안으로 쓰지 않는다. 재실행하면 디자이너가 진단을 받아 다시 고친다" >&2; exit 1; }
    jq -e --arg b "$(contract_file_sha "$CONTRACT_FILE")" --arg c "$(contract_file_sha "$DRAFT_FROM_CANDIDATE")" '.base_sha256 == $b and .candidate_sha256 == $c' "$draft_rejection" > /dev/null 2>&1 \
      || { echo "[FAIL] 이 candidate 는 지금 정본의 것이 아니다(거부 기록 $draft_rejection 의 기준 sha·candidate sha 와 다름) — 초안으로 쓰지 않는다. --contract-draft 로 현재 정본에서 다시 시작한다" >&2; exit 1; }
  fi
  if [ -e "$CONTRACT_DRAFT" ]; then
    [ "$REPLACE_DRAFT" = 1 ] || { echo "[FAIL] 초안이 이미 있다($(pwd -P)/$CONTRACT_DRAFT) — 덮지 않는다. 그 초안을 고쳐 일반 실행으로 수용하거나, 쓰지 않을 초안이면 같은 명령에 --replace-draft 를 붙인다(지우지 않고 $CONTRACT_DRAFTS_DIR 아래로 보관한 뒤 새로 쓴다)" >&2; exit 1; }
    draft_kept="$CONTRACT_DRAFTS_DIR/replaced-$(date '+%Y%m%d-%H%M%S')-$$"
    mkdir -p "$CONTRACT_DRAFTS_DIR" && mv "$CONTRACT_DRAFT" "$draft_kept.toon" && { [ ! -f "$CONTRACT_DRAFT_BASE" ] || mv "$CONTRACT_DRAFT_BASE" "$draft_kept.base"; } \
      || { echo "[FAIL] 이전 초안을 보관하지 못함: $draft_kept.toon" >&2; exit 1; }
    echo "[contract-draft] 이전 초안을 보관했다: $(pwd -P)/$draft_kept.toon"
  fi
  contract_file_sha "$CONTRACT_FILE" > "$CONTRACT_DRAFT_BASE.tmp.$$" && mv "$CONTRACT_DRAFT_BASE.tmp.$$" "$CONTRACT_DRAFT_BASE" \
    && if [ -n "$DRAFT_FROM_CANDIDATE" ]; then cp "$DRAFT_FROM_CANDIDATE" "$CONTRACT_DRAFT.tmp.$$"; else feature_contract encode "$CONTRACT_FILE" > "$CONTRACT_DRAFT.tmp.$$"; fi && mv "$CONTRACT_DRAFT.tmp.$$" "$CONTRACT_DRAFT" \
    || { echo "[FAIL] 초안을 쓰지 못함: $(pwd -P)/$CONTRACT_DRAFT" >&2; exit 1; }
  echo "[contract-draft] 초안: $(pwd -P)/$CONTRACT_DRAFT (기준 정본 sha $(cat "$CONTRACT_DRAFT_BASE")${DRAFT_FROM_CANDIDATE:+, 내용은 디자이너 candidate $DRAFT_FROM_CANDIDATE}) — 고친 뒤 일반 실행이 수용한다"
  echo "$(contract_plan_hint)"
  echo "$(contract_evidence_hint)"
  exit 0
fi

# ---------- --feature <id> --cost-report: 읽기 전용 비용 조회 (모델·훅 0회, 러너 락·run-state·원장·바인딩 기록 없음) ----------
# --contract-show 처럼 기존 worktree 만 찾는다(부트스트랩·live.log·mkdir 없음). 계산은 scripts/lib/parent-usage.sh parent_usage_cost_report 가 한다.
if [ "$COST_REPORT" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --cost-report 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$APPLY_UNAPPROVED" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ -z "$CONTRACT_READONLY" ] && [ "$FINALIZE_DIAGNOSE" = 0 ] \
    || { echo "[FAIL] --cost-report 는 읽기 전용이다 — 다른 동작 옵션과 함께 쓸 수 없다" >&2; exit 1; }
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  # worktree 를 정리한 피처(finalize 뒤)는 가장 최근 archive 의 기록으로 조회한다 — 그 결속의 런타임이 이 러너다(위 결속 검사)
  cost_tree="$WORKTREE"; [ -n "$cost_tree" ] || cost_tree="$(feature_worktree_path "$FEATURE_ID" "$(feature_main_root)")"
  if [ ! -d "$cost_tree" ] && cost_archive="$(feature_finalize_latest_record "$archive_root" "$FEATURE_ID")"; then
    parent_usage_cost_report "$(dirname "$cost_archive")" "$FEATURE_ID" "$COST_REPORT_JSON" archive; exit $?
  fi
  feature_worktree_locate_readonly "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] --cost-report: 기존 피처 worktree 를 확인하지 못함 (--feature $FEATURE_ID)" >&2; exit 1; }
  cd "$FEATURE_ROOT"
  parent_usage_cost_report "$FEATURE_ROOT" "$FEATURE_ID" "$COST_REPORT_JSON"; exit $?
elif [ "$COST_REPORT_JSON" = 1 ] && [ "$CONTRACT_IMPACT" = 0 ]; then
  echo "[FAIL] --json 은 --cost-report 또는 --contract-impact 와 함께만 쓴다" >&2; exit 1
fi

# ---------- --feature <id> --finalize-diagnose: 기존 반영 archive 와 지금 원본의 읽기 전용 대조 (모델 0회, 쓰기 0) ----------
if [ "$FINALIZE_DIAGNOSE" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --finalize-diagnose 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$APPLY_UNAPPROVED" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ -z "$CONTRACT_READONLY" ] \
    || { echo "[FAIL] --finalize-diagnose 는 읽기 전용이다 — 다른 동작 옵션과 함께 쓸 수 없다" >&2; exit 1; }
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  exec </dev/null
  feature_finalize_diagnose "$FEATURE_ID" "$DIAGNOSE_ARCHIVE"; exit $?
elif [ -n "$DIAGNOSE_ARCHIVE" ]; then
  echo "[FAIL] --archive-dir 는 --finalize-diagnose 와 함께만 쓴다" >&2; exit 1
fi

# ---------- --feature <id> --finalize: DONE 된 피처 worktree 결과를 원본에 커밋 없이 반영하고 정리 (사용자 승인 뒤에만) ----------
# 파이프라인 stage 가 아니다 — 부트스트랩·러너 락·live.log 어느 것도 거치지 않고, 기존 worktree 를 찾아(없으면 만들지 않음) 검증·archive·
# B/O/F 3-way 반영·정리만 한다(scripts/feature-worktree.sh 의 finalize 절). 원본에서 실행한다. 종료 코드:
#   0 FINALIZED(또는 already finalized)  2 FINALIZE_CONFLICT / FINALIZE_MERGE_FAILED·UNVERIFIED / APPLY_INCOMPLETE / APPLIED_CLEANUP_INCOMPLETE(사용자 확인)
#   1 거부·오류(원본·worktree 불변)
if [ "$FINALIZE" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --finalize 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] || { echo "[FAIL] --finalize 와 --new 는 함께 쓸 수 없다" >&2; exit 1; }
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  source "$SKILL_DIR/scripts/fast-check.sh"
  exec </dev/null
  FINALIZE_ACCEPT_MERGE="$ACCEPT_MERGE"
  if feature_worktree_finalize "$FEATURE_ID" "$BRANCH" "$WORKTREE"; then skill_reference_hint FINALIZE FINALIZED; feature_result_block 0 FINALIZE FINALIZED ""; exit 0; else rc=$?; fi
  case "$rc" in
    2) skill_reference_hint FINALIZE NEED_USER; feature_result_block 2 FINALIZE NEED_USER ""; exit 2;;
    *) echo "[FAIL] finalize 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨" >&2; skill_reference_hint FINALIZE REJECTED
       feature_result_block 1 FINALIZE REJECTED "finalize 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨"; exit 1;;
  esac
fi
# 사용자 수용(리뷰 미승인) 결과의 반영: 정상 finalize 엔진(B/O/F 3-way·임시 index·archive)을 미승인 모드로 쓴다. DONE·approved.fingerprint 를 요구하지도 만들지도 않는다.
#   --plan                 읽기 전용 계획(원본·index·worktree·archive 불변)
#   --accept-merge <tree>  병합 결과가 검사한 F 와 다를 때, 계획이 보여 준 그 merge tree 를 검사 없이 반영하겠다는 사용자 결정
# 종료 코드: 0 APPLIED_UNAPPROVED(또는 이미 반영)·계획 출력  2 충돌·병합 결과 미검증(사용자 결정 필요)  1 거부·오류(원본·worktree 불변)
if [ "$APPLY_UNAPPROVED" = 1 ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  exec </dev/null
  FINALIZE_MODE=unapproved; FINALIZE_PLAN_ONLY="$APPLY_PLAN"; FINALIZE_ACCEPT_MERGE="$ACCEPT_MERGE"; FINALIZE_RESOLVE_CONFLICTS="$RESOLVE_CONFLICTS"
  FEATURE_RESULT_NO_PERSIST="$APPLY_PLAN"
  apply_reason="$( [ "$APPLY_PLAN" = 1 ] && echo PLAN || echo APPLIED_UNAPPROVED)"
  if feature_worktree_finalize "$FEATURE_ID" "$BRANCH" "$WORKTREE"; then skill_reference_hint APPLY_UNAPPROVED "$apply_reason"; feature_result_block 0 APPLY_UNAPPROVED "$apply_reason" ""; exit 0; else rc=$?; fi
  case "$rc" in
    2) skill_reference_hint APPLY_UNAPPROVED NEED_USER; feature_result_block 2 APPLY_UNAPPROVED NEED_USER ""; exit 2;;
    *) echo "[FAIL] 미승인 반영 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨" >&2; skill_reference_hint APPLY_UNAPPROVED REJECTED
       feature_result_block 1 APPLY_UNAPPROVED REJECTED "미승인 반영 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨"; exit 1;;
  esac
fi

# ---------- --contract-impact: 읽기 전용 미리 보기의 인자 검사 ----------
# 미리 보기는 아무것도 만들지 않는다 — 피처 worktree 를 부트스트랩하지 않고(기존 것을 찾아 검증만), 안전 게이트 설정을 복사하지 않고,
# 산출물을 옮기는 --new 나 리뷰 시도를 여는 --new-review-attempt 와 함께 쓰지 않는다.
LOCATE_ONLY=""          # 기존 worktree 를 찾기만 하는 모드(--contract-impact·--record-decision) — worktree·게이트 설정·산출물 디렉터리를 만들지 않는다
IMPACT_GATE_SOURCE=""   # 미리 보기에서 worktree 로 옮겨 가기 전의 원본 root — 누락된 안전 게이트 설정을 복사 없이 보고하는 데만 쓴다
if [ "$CONTRACT_IMPACT" = 1 ]; then
  [ "$FINALIZE" = 0 ] && [ "$NEW" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --contract-impact 는 읽기 전용 미리 보기다 — --new / --finalize / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
  LOCATE_ONLY=--contract-impact
elif [ -n "$RECORD_DECISION_INPUT" ]; then
  LOCATE_ONLY=--record-decision
elif [ -n "$CONTRACT_CHANGE_APPLY" ]; then
  LOCATE_ONLY=--contract-change-apply
elif [ "$SUPERSEDE_DOC_GAP" = 1 ]; then
  LOCATE_ONLY=--supersede-doc-gap
elif [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then
  LOCATE_ONLY=--contract-change-hold
elif [ -n "$CONTRACT_CHANGE_RESTORE" ]; then
  LOCATE_ONLY=--contract-change-restore
fi
if [ -n "$LOCATE_ONLY" ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  if [ -n "$FEATURE_ID" ]; then
    feature_worktree_locate_readonly "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] $LOCATE_ONLY: 기존 피처 worktree 를 확인하지 못함 (--feature $FEATURE_ID)" >&2; exit 1; }
  else
    [ -z "$WORKTREE" ] || [ -d "$WORKTREE" ] \
      || { echo "[FAIL] $LOCATE_ONLY: 피처 worktree 가 없다($WORKTREE) — 이 모드는 worktree 를 만들지 않는다. 진행 중인 피처에만 쓴다" >&2; exit 1; }
  fi
fi

# ---------- --feature <id>: 결정론적 전용 worktree 부트스트랩 (기본 모드) ----------
# branch feature/<id>, 경로 <main root 옆>/<repo>-feature-<id> 를 id 로 정한다. 없으면 원본의 dirty 상태(미커밋 tracked 변경·untracked)를
# bootstrap 커밋 없이 snapshot tree 로 옮겨 만들고, 있으면 그 worktree 와 그 안의 .agent-work 를 이어서 쓴다. --branch/--worktree 를
# 같이 주면 그 값이 이름을 대신한다(재실행 때도 같은 인자). 상세는 scripts/feature-worktree.sh.
FEATURE_WORKTREE_MODE=""; FEATURE_SNAPSHOT_TREE=""
if [ -n "$FEATURE_ID" ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  # 재승인은 기존 worktree 만 쓴다 — finalize 로 정리됐거나 시작하지 않은 피처에 부트스트랩이 새 worktree·브랜치를 만들지 않게 먼저 찾는다
  if [ "$REAPPROVE" = 1 ]; then
    if feature_worktree_locate_existing "$FEATURE_ID" "$BRANCH" "$WORKTREE"; then locate_rc=0; else locate_rc=$?; fi
    case "$locate_rc" in
      0) ;;
      2) echo "[FAIL] 재승인 거부 — 피처 worktree 가 없다($FEATURE_WORKTREE_PATH). finalize 로 정리됐거나 시작하지 않은 피처다 — 새 worktree 를 만들지 않는다" >&2
         skill_reference_hint DONE REAPPROVE_REJECTED
         feature_result_block 1 DONE REAPPROVE_REJECTED "피처 worktree 가 없다($FEATURE_WORKTREE_PATH) — 새 worktree 를 만들지 않는다"; exit 1;;
      *) exit 1;;
    esac
  fi
  # 새 worktree 는 자기를 만든 트리를 원본으로 기록한다 — 다른 피처 worktree 안에서 만들면 그 기록이 이 실행의 원본(설정·agent 정의의 출처)과 어긋난다
  if [ "$FEATURE_LAYOUT" = shared ] && [ -z "$LOCATE_ONLY" ] && [ ! -e "$target_tree" ] && [ "$ROOT" != "$FEATURE_ORIGIN_ROOT" ]; then
    feature_paths_fail "새 피처(--feature $FEATURE_ID)를 피처 worktree($ROOT) 안에서 시작할 수 없다 — 원본 $FEATURE_ORIGIN_ROOT 에서 실행한다"
  fi
  # 기존 worktree 만 찾는 모드는 위에서 feature_worktree_locate_readonly 로 기존 worktree 를 찾았다 — 부트스트랩(생성·게이트 복사·feature.json 기록)을 거치지 않는다
  [ -n "$LOCATE_ONLY" ] \
    || feature_worktree_bootstrap "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] 피처 worktree 부트스트랩 실패 (--feature $FEATURE_ID)" >&2; exit 1; }
  WORKTREE="$FEATURE_ROOT"; BRANCH="$FEATURE_BRANCH"
fi

# ---------- 피처 전용 git worktree (수동 모드 — --feature 없이 경로·브랜치를 직접 지정) ----------
# 같은 working tree 를 다른 세션과 공유하면 git 은 변경 소유자를 기록하지 않으므로 워커·수정자·리뷰·승인이
# 다른 세션의 미커밋 변경을 "이번 작업"으로 오인할 수 있다. 디렉터리를 분리하면 물리적으로 존재하지 않는다.
# --worktree <dir> : 없으면 `git worktree add <dir> -b <branch> HEAD` 로 만들고(--branch 필수), 있으면 그대로 쓴다.
# 이후 모든 단계(산출물 .agent-work 포함)는 그 디렉터리에서 돈다. 완료 후 main 반영은 사용자가 병합 단계에서 한다.
if [ -n "$WORKTREE" ]; then
  if [ ! -d "$WORKTREE" ]; then
    [ -n "$BRANCH" ] || { echo "[FAIL] --worktree 로 새 worktree 를 만들려면 --branch <이름> 이 필요" >&2; exit 1; }
    if git -C "$ROOT" rev-parse --verify -q "$BRANCH" >/dev/null; then
      git -C "$ROOT" worktree add "$WORKTREE" "$BRANCH" || { echo "[FAIL] git worktree add 실패" >&2; exit 1; }
    else
      git -C "$ROOT" worktree add -b "$BRANCH" "$WORKTREE" HEAD || { echo "[FAIL] git worktree add 실패" >&2; exit 1; }
    fi
    echo "[feature-run] 피처 worktree 생성: $WORKTREE (branch $BRANCH)"
  fi
  wt_root="$(git -C "$WORKTREE" rev-parse --show-toplevel 2>/dev/null)" || { echo "[FAIL] $WORKTREE 는 git worktree 가 아님" >&2; exit 1; }
  [ "$(git -C "$wt_root" rev-parse --git-common-dir)" != "$(git -C "$wt_root" rev-parse --git-dir)" ] \
    || [ "$wt_root" != "$ROOT" ] || { echo "[FAIL] --worktree 가 현재 main working tree 를 가리킴 — 분리된 디렉터리여야 한다" >&2; exit 1; }
  # gitignore 된 안전 게이트 설정(.codex, .claude/settings.json, .claude/hooks)은 --feature 모드와 같이 원본에서 복사한다(실패는 중단)
  # 미리 보기는 복사하지 않는다 — 누락은 contract_impact_report 가 보고만 한다
  [ -n "$FEATURE_ID" ] || [ -n "$LOCATE_ONLY" ] || { source "$SKILL_DIR/scripts/feature-worktree.sh"; feature_worktree_copy_gates "$ROOT" "$wt_root" || exit 1; }
  [ "$CONTRACT_IMPACT" = 0 ] || [ "$(cd "$wt_root" && pwd -P)" = "$(cd "$ROOT" && pwd -P)" ] || IMPACT_GATE_SOURCE="$ROOT"
  ROOT="$wt_root"
fi
cd "$ROOT"
# 결속은 락·계약·세션·요청·run-state 보다 먼저 만든다. 새 worktree 를 만들지 않는 모드는 대조만 한다
if [ -n "$LOCATE_ONLY" ]; then binding_require "$ROOT" || exit 1; else binding_create "$ROOT" || exit 1; fi
# 미리 보기는 산출물 디렉터리도 만들지 않는다 — 없으면 고정된 계약이 없는 것이다
if [ "$CONTRACT_IMPACT" = 1 ] && [ ! -d "$WORK_DIR" ]; then
  echo "[CONTRACT IMPACT] $ROOT/$WORK_DIR 없음 — 진행 중인 피처 산출물이 없다. 아직 고정된 계약이 없다(아무것도 만들지 않았다)"
  exit 0
fi
[ -z "$RECORD_DECISION_INPUT" ] || [ -d "$WORK_DIR" ] \
  || { echo "[FAIL] --record-decision: $ROOT/$WORK_DIR 없음 — 진행 중인 피처 산출물이 없다(아무것도 만들지 않았다)" >&2; exit 1; }

# 프로젝트 종속 경로 재바인딩 — 소스는 worktree 로 격리됐는데 규칙 파일·conventions·프로젝트 로컬 워커 스킬을 원본에서 읽으면
# 원본의 이후 변경이 이 실행에 새어 든다. 실행 엔진 위치(SKILL_DIR/FEATURE_SKILL_DIR)는 그대로 두고 프로젝트 경로만 바꾼다.
# 하위 루프(consensus/impl-review)는 로더(scripts/lib/bootstrap.sh)를 따로 source 하므로 환경 변수로 같은 값을 물려준다.
if [ "$(cd "$PROJECT_ROOT" && pwd -P)" != "$(pwd -P)" ]; then
  export FEATURE_PROJECT_ROOT="$ROOT"
  PROJECT_ROOT="$ROOT"
  CORE_RULES_FILE="$PROJECT_ROOT/.claude/hooks/core_rules.md"
  CONVENTIONS_FILE="$PROJECT_ROOT/conventions.md"
  # 미리 보기는 워커 규칙을 읽지 않고 게이트 설정을 복사하지도 않는다 — 누락은 보고만 하고(contract_impact_report) 여기서 멈추지 않는다
  [ -f "$CORE_RULES_FILE" ] || [ -n "$LOCATE_ONLY" ] || { echo "[FAIL] worktree 에 core_rules.md 없음: $CORE_RULES_FILE — .claude/hooks 를 커밋하거나 복사하라" >&2; exit 1; }
  echo "[feature-run] 프로젝트 경로 재바인딩: $PROJECT_ROOT (규칙·conventions·워커 스킬을 이 worktree 에서 읽는다)"
fi

if [ "$FEATURE_LAYOUT" = shared ]; then export FEATURE_ORIGIN_ROOT FEATURE_PROJECT_ROOT="$ROOT"; fi   # 하위 루프가 같은 두 루트를 쓴다

exec </dev/null
mkdir -p "$WORK_DIR"

# ---------- 러너 단일 실행 락 (원자적 claim) ----------
# pid 파일만으로는 "확인 → 기록" 사이에 두 러너가 같은 트리에 들어올 수 있다. mkdir 은 원자적이라 먼저 만든 쪽만 진입한다.
# 죽은 pid 가 남긴 stale 락은 회수한다. 다른 피처의 부트스트랩도 이 락의 pid 로 이 트리에 러너가 살아 있는지 본다(feature-worktree.sh).
RUNNER_LOCK_DIR="$WORK_DIR/.runner.lock"
runner_lock_pid_alive() { # pid-file
  local pid
  [ -f "$1" ] || return 1
  IFS= read -r pid < "$1"
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  kill -0 "$pid" 2>/dev/null
}
# claim 은 mkdir + pid 기록까지 한 단위다. 락은 있는데 pid 가 아직 없으면 "다른 러너가 mkdir 직후 pid 를 쓰는 중"일 수 있으므로
# stale 로 보고 훔치지 않는다(활성 락 탈취 방지가 pid 없이 죽은 극단적 stale 의 자동 회수보다 우선). pid 가 있고 죽었을 때만 회수한다.
write_runner_lock_pid() { printf '%s\n' "$$" > "$RUNNER_LOCK_DIR/pid" || { rmdir "$RUNNER_LOCK_DIR" 2>/dev/null || true; return 1; }; }
claim_runner_lock() {
  if mkdir "$RUNNER_LOCK_DIR" 2>/dev/null; then write_runner_lock_pid; return $?; fi
  [ -f "$RUNNER_LOCK_DIR/pid" ] || return 1
  runner_lock_pid_alive "$RUNNER_LOCK_DIR/pid" && return 1
  local stale="$RUNNER_LOCK_DIR.stale.${BASHPID:-$$}"
  mv "$RUNNER_LOCK_DIR" "$stale" 2>/dev/null || return 1
  rm -rf "$stale"
  mkdir "$RUNNER_LOCK_DIR" 2>/dev/null || return 1
  write_runner_lock_pid
}
# native 자동 재개(native-continuation.sh)가 띄운 실행은 락 경합을 75 로 알린다 — 감시자가 환경 오류(1)와 구별해 state 를 다시 보고 기다린다.
if ! claim_runner_lock; then
  lock_pid="$(cat "$RUNNER_LOCK_DIR/pid" 2>/dev/null || true)"
  cont_dir="$ROOT/$WORK_DIR/native-agent"
  cont_status_cmd="$(printf 'bash %q status --dir %q' "$SKILL_DIR/scripts/native-continuation.sh" "$cont_dir")"
  if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null \
    && holder_rid="$(bash "$SKILL_DIR/scripts/native-continuation.sh" status --dir "$cont_dir" --holder-pid "$lock_pid" 2>/dev/null)"; then
    echo "[FAIL] 이 트리($ROOT)에서 러너가 이미 실행 중(pid $lock_pid) — 자동 재개 요청 $holder_rid 가 진행을 소유한다. 같은 명령을 다시 실행하지 않고 [FEATURE-CONTINUATION] 알림을 기다린다. 상태 확인(읽기 전용): $cont_status_cmd" >&2
  else
    echo "[FAIL] 이 트리($ROOT)에서 러너가 이미 실행 중이거나 시작 중(pid ${lock_pid:-기록 중}) — 이 피처의 다른 러너가 돌고 있다. 같은 트리에서 러너를 두 번 돌리지 않는다. 상태 확인(읽기 전용): $cont_status_cmd. pid 없이 남은 락이 확실히 죽은 것이면 $RUNNER_LOCK_DIR 을 직접 지운다" >&2
  fi
  [ -z "${FEATURE_CONTINUATION_PARENT:-}" ] || exit 75; exit 1
fi
release_runner_lock() { [ "$(cat "$RUNNER_LOCK_DIR/pid" 2>/dev/null)" = "$$" ] && rm -rf "$RUNNER_LOCK_DIR"; return 0; }
# 부모 세션 결속 기록(parent-sessions.jsonl — 부모 오케스트레이터 사용량 귀속의 근거, scripts/lib/parent-usage.sh 가 읽는다). 락을 잡은 실행마다 한 줄, 읽기 전용 미리 보기는 제외.
# 세션 id 는 이 실행을 띄운 Claude Code 세션의 환경 값이다 — 없으면 기록하지 않는다. 기록 실패는 경고만(실행을 막지 않는다).
record_parent_session() {
  [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] && [ "$CONTRACT_IMPACT" = 0 ] || return 0
  jq -nc --arg sid "$CLAUDE_CODE_SESSION_ID" --arg pid "${CLAUDE_PID:-}" --arg cp "${FEATURE_CONTINUATION_PARENT:-}" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --arg kind "$(if [ -n "${FEATURE_CONTINUATION_PARENT:-}" ]; then echo continuation; elif [ "$NEW" = 1 ]; then echo new; elif [ "$NEW_REVIEW_ATTEMPT" = 1 ]; then echo new-review-attempt; elif [ "$FINALIZE" = 1 ]; then echo finalize; elif [ -n "$RECORD_DECISION_INPUT" ]; then echo record-decision; else echo run; fi)" \
    '{session_id: $sid, claude_pid: (if $pid == "" then null else $pid end), kind: $kind,
      continuation_parent_request_id: (if $cp == "" then null else $cp end), started_at: $at}' >> "$WORK_DIR/parent-sessions.jsonl" \
    || echo "[WARN] 부모 세션 결속 기록 실패($WORK_DIR/parent-sessions.jsonl) — 이 실행의 부모 사용량 귀속 근거가 빠진다" >&2
}
# --new 에서는 이전 결속을 archive 한 뒤 새 세션만 기록한다.
[ "$NEW" = 1 ] || record_parent_session
# 자동 재개로 뜬 실행은 락을 잡은 뒤 재개 대상이 그대로인지 본다 — 감시자의 재개 직전 확인과 락 획득 사이에 다른 실행이 처리했으면 아무것도 하지 않고 75 로 돌려준다.
if [ -n "${FEATURE_CONTINUATION_PARENT:-}" ]; then
  cont_req="$(jq -r '.request_path // empty' "$WORK_DIR/native-agent/pending.json" 2>/dev/null || true)"
  if [ "$(jq -r '.request_id // empty' "$WORK_DIR/native-agent/pending.json" 2>/dev/null || true)" != "$FEATURE_CONTINUATION_PARENT" ] \
     || [ "$(jq -r '.state // empty' "$cont_req" 2>/dev/null || true)" != RESULT_READY ]; then
    echo "[CONTINUATION] 락 획득 뒤 확인: pending 이 재개 대상 요청($FEATURE_CONTINUATION_PARENT, RESULT_READY)이 아니다 — 다른 실행이 처리했다. 아무것도 하지 않는다" >&2
    release_runner_lock; exit 75
  fi
fi

STATE="$WORK_DIR/run-state.json"
WORKER_RESULT="$WORK_DIR/worker-result.json"
WORKER_SCHEMA="$SKILL_DIR/schemas/worker-result.schema.json"

# --new에서는 tee가 live.log를 열기 전에 이전 로그를 아카이브한다.
# 열린 파일을 나중에 mv하면 tee가 아카이브된 inode에 계속 쓰게 된다.
ARCHIVE_NAME="${ARCHIVE_AS:-$(date '+%Y%m%d-%H%M%S')}"
if [ "$NEW" = 1 ] && [ -f "$WORK_DIR/live.log" ]; then
  mkdir -p "$WORK_DIR/archive/$ARCHIVE_NAME"
  mv "$WORK_DIR/live.log" "$WORK_DIR/archive/$ARCHIVE_NAME/live.log"
fi
exec > >(tee -a "$WORK_DIR/live.log") 2>&1

# 하위 루프가 같은 live.log에 tee를 중첩해 로그를 중복 기록하지 않게 한다.
export FEATURE_LIVE_TEE=1

# ---------- 상태 기록 (임시 파일 + mv 원자 교체) ----------
# state 는 재개 '힌트'다. 각 stage 진입 시 필요한 산출물 존재·지문을 별도로 확인한다.
# 재개 지점(아래 '재개 지점 결정')에서 run-state 를 읽기 전의 기록(G0·G1 의 멈춤 — 계약 변경 게이트·변조 탐지 등)은 아직 읽지 않은 누적 값을 0 으로 덮지 않는다:
#   test_retries·fast_check_retries·stale_count 와 stage 힌트는 기존 run-state 의 값을 그대로 잇는다(멈춤·보관만으로 유료 수정 한도가 초기화되지 않는다).
RUN_STATE_LOADED=0
write_state() { # stage status reason detail
  [ "${STATE_WRITES_FROZEN:-0}" = 0 ] || return 0
  local now; now="$(date '+%F %T')"
  local stage="$1" retries="${TEST_RETRIES:-0}" stale="${STALE_COUNT:-0}" fcr="${FAST_CHECK_RETRIES:-0}" state_in="$STATE"
  [ -f "$STATE" ] || state_in=/dev/null
  if [ "$RUN_STATE_LOADED" != 1 ] && [ -f "$STATE" ]; then
    retries="$(jq -r '.test_retries // 0' "$STATE")"; stale="$(jq -r '.stale_count // 0' "$STATE")"; fcr="$(jq -r '.fast_check_retries // 0' "$STATE")"
    stage="$(jq -r --arg s "$1" '.stage // $s' "$STATE")"
  fi
  # NEED_USER 멈춤에 WAIT_PLAN_ID·WAIT_PLAN_CANDIDATE(계약 변경 승인 대기)가 있으면 그 계획을 history 항목에 싣는다 — 멈춤과 기다리는 계획이 한 번의 교체로 게시된다.
  #   바로 앞 항목이 같은 사유·같은 계획의 멈춤이면 그 대기의 처음 시각(plan.since)을 잇는다. 러너는 읽지 않는다(관찰자 Feature Watch 용)
  #   기존 history 는 명령행 인자가 아니라 파일에서 읽는다 — 긴 history 가 인자 길이 한도를 넘어 상태 전이를 잃지 않게 한다(파일 없음 = 빈 history)
  jq -s --arg stage "$stage" --arg status "$2" --arg reason "$3" --arg detail "$4" --arg now "$now" \
    --argjson retries "$retries" --argjson stale "$stale" --argjson fast_check_retries "$fcr" \
    --arg plan "${WAIT_PLAN_ID:-}" --arg cand "${WAIT_PLAN_CANDIDATE:-}" \
    '(.[0].history // []) as $history
     | (if $reason=="" then null else $reason end) as $r
     | (if $status == "NEED_USER" and $plan != "" and $cand != "" then
          ($history | last) as $prev
          | {id:$plan, candidate_canonical_sha256:$cand,
             since:(if ($prev | type) == "object" and $prev.status == "NEED_USER" and $prev.reason == $r and ($prev.plan | type) == "object"
                       and $prev.plan.id == $plan and ($prev.plan.since | type) == "string" then $prev.plan.since else $now end)}
        else null end) as $p
     | {version:1, stage:$stage, status:$status, reason:$r,
      detail:(if $detail=="" then null else $detail end), test_retries:$retries, stale_count:$stale, fast_check_retries:$fast_check_retries,
      updated_at:$now, history:($history + [{stage:$stage,status:$status,reason:$r,at:$now} + (if $p == null then {} else {plan:$p} end)])}' \
    "$state_in" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}
log() { echo "[$(date '+%F %T')] [feature-run] $*"; }
# [Added: GOAL-6] 종료 공통 비용 보고 — DONE 뿐 아니라 NEED_USER/NEED_DOCS/ENV_ERROR 로 멈출 때도 usage_summary 의 같은 숫자로 보고하고 usage-summary.json 을 갱신한다.
# 일반 중단은 요약 직전에 부모 전사를 한 번 수집한다(완료·재조회는 사후 보고서가 이미 수집했다). 수집이 실패하거나 온전하지 않으면 확인한 부모 금액을 부분 집계(partial)로 낸다.
# 자식은 usage.jsonl 을 다시 집계할 뿐이라 이중 카운트가 없다. usage.jsonl 도 귀속된 부모 요청도 없으면(실제 invocation 전 실패) 빈 상태로 표시한다. 모델 호출 없음, 종료 코드·상태 불변.
report_usage_on_exit() { # [terminal-observation]
  # 완료 상태 보호는 그대로 유지한다. 확정 종료/재조회에서만 파생 비용 요약을 갱신한다.
  [ "${STATE_WRITES_FROZEN:-0}" = 0 ] || [ "${1:-}" = terminal-observation ] || return 0
  local summary cost_line marked collected='{"sessions":[]}'
  if [ "${1:-}" != terminal-observation ] && ! collected="$(parent_usage_collect "$ROOT" 2>/dev/null)"; then
    collected='{"sessions":[{"incomplete":["수집 실패"]}]}'
    log "[WARN] 부모 오케스트레이터 사용량 수집 실패 — 부모 비용은 이전에 확인한 금액까지만 반영한다(0 달러 아님)"
  fi
  if ! summary="$(usage_summary "$WORK_DIR/usage.jsonl" 2>/dev/null)"; then
    log "[WARN] 비용(usage_summary): $WORK_DIR/usage.jsonl 을 집계하지 못했다(읽을 수 없는 줄이 있을 수 있다) — 비용 미관측(0 달러 아님), usage-summary.json 은 갱신되지 않았다"
    return 0
  fi
  if [ "$summary" = '{}' ]; then
    log "비용(usage_summary): child invocation 없음 — usage.jsonl 없음(시작 전 중단)"
    return 0
  fi
  if jq -e 'any(.sessions[]; .incomplete | length > 0)' <<< "$collected" >/dev/null 2>&1 \
    && marked="$(jq 'if .main_orchestrator.status == "observed" then .main_orchestrator.status = "partial" else . end' <<< "$summary")"; then
    summary="$marked"
  fi
  printf '%s\n' "$summary" > "$WORK_DIR/usage-summary.json.tmp" && mv "$WORK_DIR/usage-summary.json.tmp" "$WORK_DIR/usage-summary.json" \
    || log "[WARN] 비용 요약 파일을 갱신하지 못했다: $WORK_DIR/usage-summary.json"
  cost_line="$(usage_cost_report_line "$WORK_DIR/usage.jsonl" "$summary")" || cost_line=""
  [ -z "$cost_line" ] || log "$cost_line (상세: $WORK_DIR/usage-summary.json)"
  return 0
}
stop_need_user() { # reason detail
  log "NEED_USER ($1): $2"
  # 복구 정지는 모두 판정을 싣는다 — 분류를 넘기지 않은 정지 지점도 모델을 부를 수 없는 판정으로 끝난다.
  if [ -z "${FEATURE_RESULT_RECOVERY:-}" ]; then
    case "$1" in
      UNIT_CHECKPOINT_CHAIN_STALE) recovery_guard_publish BLOCKED_UNSAFE GUARD_UNCLASSIFIED;;
      WORKER_OUTCOME_UNCERTAIN)
        if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then recovery_guard_publish BLOCKED_UNSAFE GUARD_UNCLASSIFIED; fi;;
    esac
  fi
  [ -z "${FEATURE_RESULT_RECOVERY:-}" ] || log "사슬 복구 판정: $FEATURE_RESULT_RECOVERY"
  write_state "$STAGE" NEED_USER "$1" "$2"
  report_usage_on_exit
  skill_reference_hint NEED_USER "$1"
  feature_result_block 2 NEED_USER "$1" "$2"
  exit 2
}
stop_need_docs() {
  log "NEED_DOCS ($1): $2"
  write_state "$STAGE" NEED_DOCS "$1" "$2"
  report_usage_on_exit
  skill_reference_hint NEED_DOCS "$1"
  feature_result_block 3 NEED_DOCS "$1" "$2"
  exit 3
}
# ---------- native Agent 인계 (scripts/native-agent-bridge.sh) ----------
# exit 42 NATIVE_AGENT_REQUIRED: 실패도 사용자 질문도 아니다 — 메인 Claude Code 가 pending 요청을 dispatch(또는 완료 대기)한 뒤 같은 명령을 재실행한다.
# 하위 루프(consensus/impl-review)가 42 로 끝났을 때와 이 프로세스 안의 호출(run_worker)이 요청을 발행했을 때 모두 여기로 온다 — ENV_ERROR·성공으로 바꾸지 않는다.
# exit 42 전에 결과 준비 뒤의 재개 책임을 런타임 감시자(scripts/native-continuation.sh)에 넘긴다 — dispatch 안내보다 먼저.
# 감시자를 띄우지 못하면 dispatch 안내 없이 멈춘다(요청은 PREPARED 그대로, 유료 dispatch 전). FEATURE_NATIVE_CONTINUATION=manual 은 명시적 수동 재실행 선택이다.
NATIVE_CONTINUATION_STATUS=""
NATIVE_CONTINUATION_WAIT_CMD=""   # 이미 dispatch 된 요청에 살아 있는 깨우기가 없을 때의 후속 대기 명령
native_continuation_arm() {
  [ -z "$NATIVE_CONTINUATION_STATUS" ] || return 0
  local req state rid out
  case "${FEATURE_NATIVE_CONTINUATION:-auto}" in
    auto) ;;
    manual) NATIVE_CONTINUATION_STATUS=manual; return 0;;
    *) env_error "FEATURE_NATIVE_CONTINUATION 은 auto 또는 manual 이어야 한다: '${FEATURE_NATIVE_CONTINUATION}'";;
  esac
  req="$(native_request_file)"; state="$(native_request_field '.state')"; rid="$(native_request_field '.request_id')"
  case "$state" in PREPARED|DISPATCHING|DISPATCHED|RESULT_READY) ;; *) NATIVE_CONTINUATION_STATUS=not_applicable; return 0;; esac
  # 자동 재개로 띄운 실행이 같은 요청 그대로 다시 42 면 새 감시자를 띄우지 않는다(같은 결과의 반복 재개 금지 — 감시자가 RESUME_NO_PROGRESS 로 남긴다).
  if [ "${FEATURE_CONTINUATION_PARENT:-}" = "$rid" ]; then NATIVE_CONTINUATION_STATUS=no_progress; return 0; fi
  if out="$(bash "$SKILL_DIR/scripts/native-continuation.sh" start --dir "$(native_dir)" --request "$req" --launch-root "$LAUNCH_ROOT" \
        --runner "$SKILL_DIR/scripts/feature-run.sh" ${FEATURE_ID:+--feature "$FEATURE_ID"} --origin "$LAUNCH_ORIGIN" --launch-env "$LAUNCH_ENV_JSON" --launch-env-names "$LAUNCH_ENV_NAMES_JSON" --resume-argv "$RESUME_ARGV_JSON" --runtime-id "$(binding_runtime_id)" 2>&1)"; then
    NATIVE_CONTINUATION_STATUS=armed
    NATIVE_CONTINUATION_WAIT_CMD="$(sed -n 's/^\[CONTINUATION\] WAKE_UNREGISTERED wait-command: //p' <<< "$out")"
    log "$out"
    return 0
  fi
  NATIVE_CONTINUATION_STATUS=failed
  NATIVE_DISPATCH_PRINTED=1
  stop_need_user NATIVE_CONTINUATION_UNAVAILABLE "native 요청 $rid($state)의 자동 재개 감시자를 띄우지 못했다 — dispatch 하지 않는다(요청은 그대로, 모델 호출 0회): $out. 원인을 해소한 뒤 같은 feature-run 명령을 다시 실행한다. 감시 없이 수동 재실행으로 진행하려면 사용자 결정 뒤 FEATURE_NATIVE_CONTINUATION=manual 로 실행한다"
}
stop_native_required() {
  local req state range_ok=0 detail
  native_continuation_arm
  req="$(native_request_file)"; state="$(native_request_field '.state')"
  case "$state" in
    DISPATCHED|RESULT_READY) range_ok=1;;
    PREPARED) case "$(native_request_field '.agent_definition_written')" in ""|null) range_ok=2;; esac;;
  esac
  log "NATIVE_AGENT_REQUIRED (request $(native_request_field '.request_id'), $(native_request_field '.role'), state ${state:-?}): $req"
  detail="native Agent 요청 $req — 메인 Claude Code 가 pending.json 의 dispatch 한 줄로 Agent/SendMessage 를 한 번 호출한다(DISPATCHING·DISPATCHED 면 다시 보내지 않는다). 재개: $( [ "$NATIVE_CONTINUATION_STATUS" = armed ] && echo "결과 준비 뒤 자동(감시자)" || echo "같은 명령 재실행(${NATIVE_CONTINUATION_STATUS:-감시 없음})")"
  # 러너 출력 축약(scripts/hooks/tool-output.sh)은 결과 블록의 detail 만 남긴다 — 후속 대기 명령은 여기에도 싣는다
  [ -z "$NATIVE_CONTINUATION_WAIT_CMD" ] || detail="$detail. 후속 대기 필요(이 세대를 기다리는 깨우기 없음): Bash run_in_background: true 로 한 번 실행한다 — $NATIVE_CONTINUATION_WAIT_CMD"
  write_state "$STAGE" NATIVE_AGENT_REQUIRED "${state:-PREPARED}" "$detail"
  [ -n "${NATIVE_DISPATCH_PRINTED:-}" ] || native_print_dispatch
  report_usage_on_exit
  skill_reference_hint NATIVE_AGENT_REQUIRED "" "$range_ok"
  feature_result_block 42 NATIVE_AGENT_REQUIRED "${state:-PREPARED}" "$detail"
  exit 42
}
# 하위 루프는 dispatch 안내를 출력하지 않고 42 로 올린다 — 이 프로세스가 감시자를 띄운 뒤에 출력한다(감시 준비 전의 안내로 dispatch 되지 않게).
export FEATURE_NATIVE_DEFER_PRINT=1
# 브리지가 이 프로세스 안에서 요청을 발행·거부했을 때 부르는 콜백(하위 루프에는 정의되지 않는다 — 그쪽은 종료 코드로 올라온다).
native_on_required() { NATIVE_DISPATCH_PRINTED=1; stop_native_required; }
# NATIVE_AGENT_RESTART_REQUIRED 는 결과 불수용이 아니다 — 요청을 만들기 전(또는 PREPARED 요청을 dispatch 하기 전)에 agent 정의의 등록 증거가 없어 멈춘 것이다.
# 같은 43 경로로 올라오지만 사유 코드를 그대로 NEED_USER 의 reason 으로 쓴다(세션 재시작 뒤 같은 명령을 재실행하면 진행한다).
native_on_rejected() {
  [ "$1" != NATIVE_AGENT_RESTART_REQUIRED ] || stop_need_user NATIVE_AGENT_RESTART_REQUIRED "$2"
  stop_need_user NATIVE_RESULT_REJECTED "native Agent 결과 불수용 — $1: $2. 자동 재호출·자동 원복·자동 fresh 없음. 요청·캡처: $WORK_DIR/native-agent/ (pending.json, requests/, results/). 그대로 재실행하면 모델 호출 0회로 같은 사유로 멈춘다"
}
# 하위 루프의 종료 코드 42/43/44 를 그대로 올린다(모든 stage 의 case 가 먼저 부른다).
# 44 = 하위 루프가 새 유료 호출 직전에 비용 예산으로 멈췄다(scripts/lib/cost-budget.sh) — 그 기록(cost-budget-stop.json)의 사유로 이 프로세스가 같은 멈춤을 한다.
native_propagate_rc() { # rc
  local stop
  case "$1" in
    42) stop_native_required;;
    43) native_on_rejected "$(cut -d: -f1 "$WORK_DIR/native-agent/last-rejection.txt" 2>/dev/null || echo NATIVE_RESULT_REJECTED)" "$(cut -d: -f2- "$WORK_DIR/native-agent/last-rejection.txt" 2>/dev/null | sed 's/^ //')";;
    44) stop="$WORK_DIR/cost-budget-stop.json"
        jq -e '(.reason | type) == "string" and (.detail | type) == "string"' "$stop" >/dev/null 2>&1 \
          || env_error "하위 루프가 비용 예산 멈춤(exit 44)으로 끝났지만 그 기록($stop)을 읽지 못했다"
        [ "$(jq -r '.status' "$stop")" != ENV_ERROR ] || env_error "$(jq -r '.detail' "$stop")"
        stop_need_user "$(jq -r '.reason' "$stop")" "$(jq -r '.detail' "$stop")";;
  esac
}
env_error() {
  log "ENV_ERROR: $*"
  write_state "${STAGE:-preflight}" ENV_ERROR ENV_ERROR "$*"
  report_usage_on_exit
  skill_reference_hint ENV_ERROR ""
  feature_result_block 1 ENV_ERROR ENV_ERROR "$*"
  exit 1
}
# [Modified: 리뷰 3] 예기치 않은 종료(set -e·시그널 등 명시적 종료 함수를 거치지 않은 경로)에도 비용 보고를 남긴다. 명시적 경로(DONE/stop_need_user/
# stop_need_docs/env_error)는 이미 report_usage_on_exit 를 불렀고 상태를 기록했으므로, 여기서는 상태가 아직 ENV_ERROR 가 아닐 때만 1회 보고한다(이중 출력 없음).
# 결과 블록은 명시적 종료가 이미 냈으면 다시 내지 않는다. 동결된(DONE·사용자 수용) 실행의 exit 1 은 재승인 거부·인자 조합 거부다 — 상태를 쓰지 않으므로 블록도 내지 않는다.
# 사유를 이미 아는 exit 1 은 '예기치 않은 종료'가 아니다 — 그 문장을 결과 블록의 detail 로 쓴다
FEATURE_EXIT_DETAIL=""
fail_known() { FEATURE_EXIT_DETAIL="$*"; echo "[FAIL] $*" >&2; exit 1; }
on_unexpected_exit() { # rc
  local why="${FEATURE_EXIT_DETAIL:-예기치 않은 종료 (exit $1)}"
  if ! jq -e '.status=="ENV_ERROR"' "$STATE" >/dev/null 2>&1; then
    write_state "${STAGE:-preflight}" ENV_ERROR ENV_ERROR "$why"
    [ -z "${WORK_DIR:-}" ] || report_usage_on_exit
  fi
  [ "${STATE_WRITES_FROZEN:-0}" = 1 ] || feature_result_block "$1" ENV_ERROR ENV_ERROR "$why"
}
# 미리 보기는 어느 종료 경로(preflight 의 env_error·예기치 않은 종료 포함)에서도 run-state·usage-summary 를 쓰지 않는다 —
# 조회가 DONE 을 ENV_ERROR 로 덮으면 다음 일반 재실행이 DONE 조기 종료를 지나쳐 다시 돈다. 사유는 로그·종료 코드로만 남는다.
if [ "$CONTRACT_IMPACT" = 1 ]; then write_state() { :; }; report_usage_on_exit() { :; }; feature_result_block() { :; }; fi
# 답 기록도 run-state·usage-summary·last-result.json 을 쓰지 않는다 — 대기 중인 반환이 다음 일반 실행의 재개 근거다. 결과 블록은 출력만 한다.
if [ -n "$RECORD_DECISION_INPUT" ]; then write_state() { :; }; report_usage_on_exit() { :; }; FEATURE_RESULT_NO_PERSIST=1; fi
# 계약 변경 적용도 run-state 를 쓰지 않는다 — 적용 뒤 일반 실행이 산출물로 재개 지점을 정한다
if [ -n "$CONTRACT_CHANGE_APPLY$CONTRACT_CHANGE_RESTORE" ] || [ "$SUPERSEDE_DOC_GAP" = 1 ] || [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then write_state() { :; }; report_usage_on_exit() { :; }; FEATURE_RESULT_NO_PERSIST=1; fi
# DONE 피처의 재실행(옵션 없음·--reapprove)은 run-state·usage-summary 를 쓰지 않는다. DONE 분기 앞의 기존 중단점(결정 태그 검사·환경 오류)도
# stop_need_user·env_error·EXIT trap 으로 상태를 쓰는데, DONE 이 NEED_USER·ENV_ERROR 로 바뀌면 다음 옵션 없는 재실행이 유료 단계로 이어진다.
# --new 는 산출물을 옮기고 상태를 새로 시작하므로 제외한다. 해제는 reapprove_start 의 review RUNNING 전이만 한다.
STATE_WRITES_FROZEN=0
if [ "$NEW" = 0 ] && jq -e '.status=="DONE" or .status=="USER_ACCEPTED_UNAPPROVED"' "$STATE" >/dev/null 2>&1; then STATE_WRITES_FROZEN=1; fi
trap 'rc=$?; case $rc in 0|2|3|42) ;; *) on_unexpected_exit "$rc";; esac; release_runner_lock' EXIT
[ -z "$FEATURE_ID" ] || log "피처 worktree: $ROOT (feature $FEATURE_ID, branch $BRANCH, $FEATURE_WORKTREE_MODE${FEATURE_SNAPSHOT_TREE:+, snapshot tree $FEATURE_SNAPSHOT_TREE}) — 문서·산출물은 $ROOT/$WORK_DIR"

# ---------- unit 유효 계약: 영향 확정 게이트 (모델 호출 0회) ----------
# 진행 흔적이 있는 unit(done.json / 워커 호출 흔적) 가운데 코드가 영향 여부를 정할 수 없는 것을 모은다:
#   NO_BASELINE      스냅샷 없는 과거 산출물 — '현재 문서가 첫 시도 당시와 같다'를 증명할 수 없다(최초 실행으로 오판 금지)
#   IMPACT_REQUIRED  완료된 unit 인데 전역 입력(conventions.md·어느 레코드도 참조하지 않는 사용자 결정·계약 버전 묶음 — closure global.json)만 바뀜
# 사용자가 $UNIT_CONTRACT_IMPACT_FILE 로 unit 마다 affected / unaffected 를 확정해야 진행한다. 조용히 '영향 없음'으로 넘어가지 않고 LLM 에게 묻지도 않는다.
#   unaffected : 기준 계약의 전역 부분을 현재로 옮긴다(스냅샷 없던 unit 은 현재 문서를 기준으로 확정). 완료 체크포인트는 그 결정 기록과 함께 유지된다.
#   affected   : 그 unit 을 stale 로 만든다 — 워커가 변경 계약을 받아 기존 구현을 대조·수정하고 targeted test 뒤에만 새 done.json 이 생긴다.
# mode check: 확정 파일이 없거나 대상과 맞지 않으면 멈춘다(합의 단계 전의 조기 확인 — 파일 적용은 문서가 확정된 worker 진입 때).  mode apply: 검증 → 적용 → 파일 소비(.used.<ts>).
# 확정은 '그때 본 계약'에 대한 것이다: 러너가 확정 대상의 지문(target_fingerprint = 대상 unit 마다 id·상태·local 계약 지문·전역 계약 지문)을
#   $UNIT_CONTRACT_IMPACT_REQUEST 와 중단 사유에 내주고, 확정 파일은 그 값을 그대로 적어야 한다(version 2). check·apply 모두 직전에 다시 계산해 대조한다 —
#   사용자가 판단한 뒤 계약 문서가 한 번 더 바뀌었으면(합의 단계의 디자이너 수정 포함) 대상 집합이 같아도 같은 확정을 적용하지 않고 모델 0회로 다시 확정을 요구한다.
#   지문 없는 옛 형식(version 1)은 무엇을 보고 확정했는지 증명할 수 없으므로 적용하지 않는다.
UNIT_CONTRACT_IMPACT_REQUEST="$WORK_DIR/unit-contract-impact.request.json"
# unit 계약 영향 확정·미리 보기(scripts/contract-impact.sh)
[ -f "$SKILL_DIR/scripts/contract-impact.sh" ] || env_error "스크립트 없음: contract-impact.sh (unit 계약 영향 확정·미리 보기) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/contract-impact.sh"
# 실행 중 계약 변경의 수용 전 게이트·승인 결속 적용·중단 복구(scripts/contract-change.sh)
[ -f "$SKILL_DIR/scripts/contract-change.sh" ] || env_error "스크립트 없음: contract-change.sh (계약 변경 수용 전 게이트) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/contract-change.sh"
# Recovery is dormant unless a previously sealed transaction exists or the
# ordinary serial unit guard detects a stale completed chain.
CHAIN_RECOVERY_PLAN=""; CHAIN_RECOVERY_ID=""; CHAIN_RECOVERY_GAP_VALIDATED=""


# ---------- preflight ----------
STAGE=preflight
# 런타임 계약 표식: 이 스크립트가 전제하는 런타임 본문(scripts/lib/) 세대. 같은 scripts/ 의 scripts/lib/runtime.sh 값과 대조해 서로 다른 버전의 scripts/ 가 섞인 설치를
# 모델 호출 전에 멈춘다. scripts/lib/runtime.sh 의 FEATURE_RUNTIME_CONTRACT_VERSION 과 함께 올린다.
REQUIRED_RUNTIME_CONTRACT_VERSION=5
[ "${FEATURE_RUNTIME_CONTRACT_VERSION:-}" = "$REQUIRED_RUNTIME_CONTRACT_VERSION" ] \
  || env_error "런타임 계약 표식(scripts/lib/runtime.sh 의 FEATURE_RUNTIME_CONTRACT_VERSION=${FEATURE_RUNTIME_CONTRACT_VERSION:-없음})이 이 스크립트가 요구하는 값($REQUIRED_RUNTIME_CONTRACT_VERSION)과 다르다 — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
require_role_bins DESIGNER VALIDATOR WORKER REVIEWER FIXER jq uuidgen envsubst git || env_error "역할별 CLI 확인 실패"
for f in consensus-loop.sh impl-review-loop.sh; do
  [ -x "$SKILL_DIR/scripts/$f" ] || env_error "스크립트 없음/실행권한 없음: $f"
done
[ -f "$SKILL_DIR/scripts/worker-invoke.sh" ] || env_error "스크립트 없음: worker-invoke.sh (run_worker)"
[ -f "$SKILL_DIR/scripts/notify-done.sh" ] || env_error "스크립트 없음: notify-done.sh (notify_feature_done)"
# 프로젝트 빠른 검사 연결(선택 기능): 실행은 리뷰 루프가 하고, 러너는 설정 여부(fast_check_configured)와 결과 처리만 쓴다. 파일이 없으면 혼합 설치다.
[ -f "$SKILL_DIR/scripts/fast-check.sh" ] || env_error "스크립트 없음: fast-check.sh (프로젝트 빠른 검사 연결) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/fast-check.sh"
[ -f "$SKILL_DIR/scripts/native-agent-bridge.sh" ] || env_error "스크립트 없음: native-agent-bridge.sh (native Agent 인계) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
# agent 정의 일괄 준비·등록 증거 게이트(아래 재개 지점 결정 뒤에 부른다). 옛 브리지면 정의 충돌로 오인되는 실패가 아니라 혼합 설치로 멈춘다.
declare -F native_definitions_preflight native_definition_gate >/dev/null \
  || env_error "scripts/native-agent-bridge.sh 에 native_definitions_preflight/native_definition_gate 가 없다 — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
# 구현 후 DOC_GAP 범위 확장은 scripts/lib/ 의 함수다. 런타임 계약 표식은 올리지 않는다
# (그 값은 native 요청의 스킬 지문에 들어가 진행 중 요청을 무효로 만든다) — 대신 이름으로 혼합 설치를 가린다.
declare -F doc_gap_scope_extension_apply doc_gap_scope_extension_hint >/dev/null \
  || env_error "scripts/lib/ 에 doc_gap_scope_extension_apply/doc_gap_scope_extension_hint 가 없다 — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
# Codex App Server backend 연결부. 없으면 혼합 설치다 — Codex 역할을 codex exec 로 조용히 돌리지 않고 여기서 멈춘다(런타임 실행 파일은 아래 G0 의 runtime_artifact_verify 가 본다).
[ -f "$SKILL_DIR/scripts/codex-app-server.sh" ] || env_error "스크립트 없음: codex-app-server.sh (Codex App Server backend) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
# Unit 정적 검사·위험도별 검증은 같은 파일의 엔진을 쓴다. scripts/ 만 옛 버전이면(헬퍼 없음) 설정된 검사를 조용히 건너뛰게 되므로 혼합 설치로 멈춘다.
declare -F unit_check_run risk_verify_run unit_check_policy_missing_paths check_plan_prepare contract_plan_prepare contract_evidence_prepare check_digest_path >/dev/null \
  || env_error "scripts/fast-check.sh 에 unit_check_run/risk_verify_run/unit_check_policy_missing_paths/check_plan_prepare/contract_plan_prepare/contract_evidence_prepare/check_digest_path 가 없다 — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
# 테스트 실행 한도: 첫 모델 호출 전에 확인한다(0 으로 한도를 끄는 길은 없다). 계약·체크포인트·세션 지문에는 넣지 않는다.
[[ "${TARGETED_TEST_TIMEOUT_SEC:-1800}" =~ ^[1-9][0-9]*$ ]] || env_error "TARGETED_TEST_TIMEOUT_SEC='${TARGETED_TEST_TIMEOUT_SEC:-}' — 양의 정수(초)여야 한다"
[[ "${VERIFY_TIMEOUT_SEC:-3600}" =~ ^[1-9][0-9]*$ ]] || env_error "VERIFY_TIMEOUT_SEC='${VERIFY_TIMEOUT_SEC:-}' — 양의 정수(초)여야 한다"
# ---------- 기준선 기록 신원·고지·귀속(모델 0회) ----------
# 기준선 사전 검사(baseline_check_run, 아래 상태 기계 앞)가 쓰는 기록 버전·ignored 입력 digest 와, 최종 verify·사용자 수용 검사·사후 보고서가 읽는 고지·귀속.
# 최상위 흐름(이미 DONE 인 재실행·사용자 수용)이 상태 기계보다 먼저 부르므로 여기서 정의한다.
BASELINE_RECORD_VERSION=5
# 러너의 내부 웨이크 식별자는 프로젝트 검사 입력이 아니다. 해시와 검사 프로세스 양쪽에서 같은 변수를 제거한다.
BASELINE_ENV_UNSET_ARGS=(-u FEATURE_CONTINUATION_PARENT -u FEATURE_CONTINUATION_GENERATION)
baseline_env_fingerprint() {
  # jq reads the actual process environment (including entries that are not Bash identifiers).
  # Only the digest reaches stdout; never persist environment values.
  (set -o pipefail
   env "${BASELINE_ENV_UNSET_ARGS[@]}" jq -cnS 'env | del(._, .SHLVL)' | sha256_stdin)
}
BASELINE_NOTICE="$WORK_DIR/baseline-notice.json"
baseline_ignored_digest() { # stdout: worktree 의 ignored 입력(작업 디렉터리 제외) 종류·경로·내용 digest. 계산하지 못하면 사유를 stdout 에 내고 1
  local dir="$WORK_DIR/baseline-check" p h target n_files n_hashes
  git ls-files -z --others --ignored --exclude-standard > "$dir/ignored.z" || { echo "git ls-files 실패"; return 1; }
  { : > "$dir/ignored-files.txt" && : > "$dir/ignored-other.z"; } || { echo "목록 파일 준비 실패"; return 1; }
  while IFS= read -r -d '' p; do
    case "$p" in "$WORK_DIR"|"$WORK_DIR"/*) continue;; esac
    if [ -L "$p" ]; then
      target="$(readlink "$p")" || { echo "링크를 읽지 못함: $p"; return 1; }
      printf 'link\0%s\0%s\0' "$p" "$target" >> "$dir/ignored-other.z" || { echo "목록 기록 실패"; return 1; }
    elif [ -f "$p" ]; then
      case "$p" in *$'\n'*) echo "줄바꿈이 든 경로: $p"; return 1;; esac
      printf '%s\n' "$p" >> "$dir/ignored-files.txt" || { echo "목록 기록 실패"; return 1; }
      if [ -x "$p" ]; then printf 'exec\0%s\0' "$p" >> "$dir/ignored-other.z" || { echo "목록 기록 실패"; return 1; }; fi
    else
      printf 'other\0%s\0\0' "$p" >> "$dir/ignored-other.z" || { echo "목록 기록 실패"; return 1; }
    fi
  done < "$dir/ignored.z"
  git hash-object --no-filters --stdin-paths < "$dir/ignored-files.txt" > "$dir/ignored-hashes.txt" 2>/dev/null || { echo "git hash-object 실패"; return 1; }
  n_files="$(wc -l < "$dir/ignored-files.txt")" && n_hashes="$(wc -l < "$dir/ignored-hashes.txt")" && [ "$n_files" -eq "$n_hashes" ] \
    || { echo "내용 해시 수가 파일 수와 다름"; return 1; }
  { while IFS= read -r p <&3 && IFS= read -r h <&4; do printf 'file\0%s\0%s\0' "$p" "$h"; done 3< "$dir/ignored-files.txt" 4< "$dir/ignored-hashes.txt"
    cat "$dir/ignored-other.z"; } | sha256_stdin || { echo "digest 계산 실패"; return 1; }
}
# 기준선 상태를 한 곳에서 정한다 — [BASELINE] 줄·귀속·사후 보고서가 모두 이 파일을 읽는다(사후 보고서는 다시 판정하지 않는다).
# applicable = version 3 · WORKER_ENTRY · tree 가 worker-baseline.tree · 두 명령이 지금과 같음. unchecked_reason 은 귀속과 무관하게 기존 실패를 검사하지 않은 이유(없으면 null)
baseline_notice_write() {
  local record="$WORK_DIR/baseline-check.json" wb="" rec=null env_key configured=true
  [ "${BASELINE_CHECK:-1}" != 0 ] || configured=false
  [ ! -f "$WORK_DIR/worker-baseline.tree" ] || wb="$(cat "$WORK_DIR/worker-baseline.tree")" || return 1
  [ ! -f "$record" ] || rec="$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else null end' "$record" 2>/dev/null)" || rec=null
  [ -n "$rec" ] || rec=null
  env_key="$(baseline_env_fingerprint)" || return 1
  jq -n --argjson c "$configured" --argjson r "$rec" --arg wb "$wb" --arg tc "$TEST_CMD" --arg lc "$LINT_CMD" --arg ek "$env_key" --argjson v "$BASELINE_RECORD_VERSION" '
    ($r != null and $r.version == $v and ($r.commands | type) == "object"
     and ($r.commands.test | type) == "object" and ($r.commands.lint | type) == "object"
     and ([$r.env_key, $r.phase, $r.tree, $r.status, $r.checked_at] | all(type == "string"))) as $readable
    | ($readable and $r.phase == "WORKER_ENTRY" and $wb != "" and $r.tree == $wb
       and $r.commands.test.command == $tc and $r.commands.lint.command == $lc) as $applicable
    | {configured: $c,
       status: (if $readable then $r.status else null end),
       phase: (if $readable then $r.phase else null end),
       checked_at: (if $readable then $r.checked_at else null end),
       commands: (if $readable then $r.commands else null end),
       applicable: $applicable,
       unchecked_reason:
         (if ($c | not) then "BASELINE_CHECK=0 — 기준선 사전 검사가 꺼져 있다"
          elif $r == null then "기준선 기록(baseline-check.json)이 없거나 읽을 수 없다"
          elif ($readable | not) then "기준선 기록의 형식(version \($r.version // "없음"))을 읽을 수 없다"
          elif $r.phase != "WORKER_ENTRY" then "기준선 기록이 워커 진입 실행이 아니다(단계 \($r.phase // "없음"))"
          elif $wb == "" or $r.tree != $wb then "기준선 기록의 tree 가 워커 기준선 tree(worker-baseline.tree)와 다르다"
          elif $r.commands.test.command != $tc or $r.commands.lint.command != $lc then "TEST_CMD·LINT_CMD 가 기준선 기록 때와 다르다"
          elif $r.env_key != $ek then "환경 키(명령에 상속된 환경 변수의 sha256)가 기준선 기록과 다르다(기록 \(($r.env_key // "없음")[0:12]), 현재 \($ek[0:12]))"
          else null end)}' > "$BASELINE_NOTICE.tmp" && mv "$BASELINE_NOTICE.tmp" "$BASELINE_NOTICE"
}
baseline_notice_line() { # stdout: baseline-notice.json 의 한 줄 요약
  jq -r 'if .unchecked_reason != null then
           "[BASELINE] 기존 실패(TEST_CMD·LINT_CMD)를 검사하지 않았다 — \(.unchecked_reason)" + (if .status != null then " (기준선 기록 \(.status), 단계 \(.phase))" else "" end)
         else "[BASELINE] 워커 진입 기준선 \(.status)(\(.phase), \(.checked_at)) — TEST_CMD \(.commands.test.status), LINT_CMD \(.commands.lint.status)" end' "$BASELINE_NOTICE"
}
# 소유 확인: 검증한 tree 가 worker-baseline.tree 에서 러너가 이미 남긴 편집 역할 호출의 전후 tree 쌍(<prefix>-before.tree → <prefix>-after.tree)만 따라 닿으면 0.
# ownership_established 로 기록된 앞선 verify 의 tree 도 닿은 것으로 센다. 수정자 라운드는 시작 tree 와 fixer-after-round-<NN>.tree 가 모두 기록돼 있을 때만 쌍이다 —
# 지금 러너는 수정자 시작 tree 를 라운드별로 남기지 않으므로 그 라운드 뒤의 tree 는 닿지 않는다. 피처 범위 안이라는 사실은 근거가 아니다.
baseline_role_trees_reach() { # tree
  local target="$1" reached edges="" f a b grown
  [ -f "$WORK_DIR/worker-baseline.tree" ] || return 1
  reached="$(cat "$WORK_DIR/worker-baseline.tree")" || return 1
  [ ! -f "$WORK_DIR/reviews/verify.history.jsonl" ] \
    || reached="$reached"$'\n'"$(jq -r 'select(.ownership_established == true) | .tree // empty' "$WORK_DIR/reviews/verify.history.jsonl" 2>/dev/null || true)"
  for f in "$WORK_DIR"/*-before.tree "$WORK_DIR"/units/*/*-before.tree; do
    [ -f "$f" ] && [ -f "${f%-before.tree}-after.tree" ] || continue
    edges="$edges$(cat "$f") $(cat "${f%-before.tree}-after.tree")"$'\n'
  done
  grown=1
  while [ "$grown" = 1 ]; do
    grown=0
    while read -r a b; do
      [ -n "$a" ] && [ -n "$b" ] || continue
      grep -qxF "$a" <<< "$reached" || continue
      grep -qxF "$b" <<< "$reached" && continue
      reached="$reached"$'\n'"$b"; grown=1
    done <<< "$edges"
  done
  grep -qxF "$target" <<< "$reached"
}
# 최종 검사 실패의 명령별 귀속(JSON 배열, 실패한 명령마다 하나). 근거는 baseline-notice.json·baseline-check.json 의 기록된 상태·신원, 명령별 종료 코드 기록,
# 역할 호출 tree 로 정한 소유 여부뿐이다 — 로그 본문·경로·메시지는 읽지 않는다. 결과는 진단에만 쓴다(결과·재시도 수·게이트를 바꾸지 않는다).
baseline_attribution() { # status-file ownership(true|false) ignored-digest|""
  local status_file="$1" owned="$2" digest="$3" record="$WORK_DIR/baseline-check.json" rec=null env_key failed=() name line st
  for name in test lint; do
    line="$(grep -m1 "^exit $name " "$status_file" 2>/dev/null)" || continue
    st="$(BOUNDED_TIMED_OUT=0 BOUNDED_GROUP_CLEANUP=not_applicable BOUNDED_EXIT_CODE="${line##* }" test_outcome_classify; echo "$TEST_OUTCOME")"
    [ "$st" != FAIL ] || failed+=("$name")
  done
  [ ! -f "$record" ] || rec="$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else null end' "$record" 2>/dev/null)" || rec=null
  [ -n "$rec" ] || rec=null
  env_key="$(baseline_env_fingerprint)" || return 1
  jq -nc --slurpfile n "$BASELINE_NOTICE" --argjson r "$rec" --argjson owned "$owned" --arg d "$digest" --arg ek "$env_key" '$ARGS.positional as $failed | $n[0] as $n
    | [$failed[] as $k | ({test: "TEST_CMD", lint: "LINT_CMD"})[$k] as $var | ($n.commands[$k].status // null) as $bs
       | (if ($n.applicable | not) then
            {result: "UNKNOWN", why: "귀속 알 수 없음 — 적용할 워커 진입 기준선 기록이 없다(\($n.unchecked_reason // "기록이 워커 기준선 tree·지금 명령과 맞지 않는다"))"}
          elif $bs == "FAIL" then
            {result: "PRE_EXISTING", why: "워커 진입 기준선에서 이미 실패한 기존 실패다. 지금 실패가 같은지·악화됐는지·추가로 새로 생겼는지는 기록으로 확인할 수 없다(불확실). 면제하지 않는다 — 최종 검사는 그대로 통과해야 한다"}
          elif $bs != "PASS" then
            {result: "UNKNOWN", why: "귀속 알 수 없음 — 워커 진입 기준선 기록의 \($var) 결과가 \($bs // "없음")다(PASS·FAIL 아님)"}
          elif ($r.env_key != $ek) or ($owned | not) then
            {result: "EXTERNAL_UNCERTAIN", why: ("외부 변경 — " + ([(if $r.env_key != $ek then "환경 키(명령에 상속된 환경 변수의 sha256)가 기준선과 다르다(기준선 \(($r.env_key // "없음")[0:12]), 지금 \($ek[0:12]))" else empty end),
                (if ($owned | not) then "검증한 tree 가 워커 기준선 tree 에서 기록된 역할 호출(워커·수정 턴)의 전후 tree 만으로 이어지지 않는다(기록된 역할 호출이 덮지 않은 변경)" else empty end)] | join("; "))
                + ". 이 실패가 피처 때문인지 외부 변경 때문인지 불확실하다")}
          elif ($r.ignored_digest == null) or $d == "" or ($r.ignored_digest != $d) then
            {result: "IGNORED_CHANGED_UNCERTAIN", why: "ignored 입력(gitignore 된 파일)의 내용 digest 가 기준선과 다르거나 계산하지 못했다 — 귀속 불확실"}
          else
            {result: "NEW", why: "피처 변경 뒤 새로 관측한 실패 — 워커 진입 기준선에서 \($var) PASS, 같은 환경 키·ignored 입력, 검증한 tree 는 기록된 역할 호출만으로 이어진다. 기록 밖 환경·외부 입력은 확인하지 않았다"} end) as $a
       | {command: $var, verify_status: "FAIL", baseline_status: $bs, result: $a.result, line: "[ATTRIBUTION] \($var) FAIL → \($a.result): \($a.why)"}]' \
    --args ${failed[@]+"${failed[@]}"}
}
# DONE 뒤 사후 분석 보고서(선택 산출물): 없거나 실패해도 파이프라인 결과를 바꾸지 않으므로 누락은 경고로만 남긴다.
post_run_report_ensure() { # 실패는 경고·진단으로만 — 종료 코드·run-state 를 바꾸지 않는다
  if ! declare -F post_run_report_write >/dev/null; then log "[WARN] 사후 분석 보고서 생략 — scripts/post-run-report.sh 없음(DONE 은 그대로)"; return 0; fi
  local err="$WORK_DIR/post-run-report.error.log" out
  baseline_notice_write || { : > "$BASELINE_NOTICE" 2>/dev/null; log "[WARN] 기준선 고지($BASELINE_NOTICE)를 쓰지 못했다 — 사후 보고서는 고지를 확인할 수 없다고 적는다"; }
  if out="$(post_run_report_write 2>&1)"; then
    [ -z "$out" ] || log "$out"
  else
    printf '[%s] %s\n' "$(date '+%F %T')" "$out" >> "$err" 2>/dev/null || true
    log "[WARN] 사후 분석 보고서 생성 실패 — DONE·exit 0 은 그대로다(진단: $err). 재실행하면 모델 호출 없이 다시 시도한다"
  fi
  return 0
}
[ ! -f "$SKILL_DIR/scripts/post-run-report.sh" ] || source "$SKILL_DIR/scripts/post-run-report.sh"

report_terminal_usage() {
  # 사후 보고서가 부모 전사를 먼저 수집한다. 종료 로그·Watch 요약은 갱신된 원장을 사용한다.
  post_run_report_ensure
  report_usage_on_exit terminal-observation
}
[ -f "$WORKER_SCHEMA" ] || env_error "스키마 없음: $WORKER_SCHEMA"
for p in worker-unit.md worker-unit-fix.md worker-fix.md worker-review-gap.md worker-check-fix.md; do
  [ -f "$SKILL_DIR/prompts/$p" ] || env_error "프롬프트 없음: $p"
done

# ---------- --contract-impact: 계약 문서 변경의 영향 미리 보기 (읽기 전용 — 모델·검사 명령 0회, run-state·체크포인트·지문 불변) ----------
# 워커가 진입한 뒤 합의 문서를 고치면 두 가지 비용이 생긴다: ① 합의 PASS 지문은 문서 전체를 해시하므로 참조되지 않는 절·메모 한 줄도 그 단계 검증자 재합의를 부른다
# ② unit 계약 지문은 references 가 가리키는 절 본문을 해시하므로 그 절을 고치면 그 unit 이(뒤 unit 이 완료돼 있으면 사슬째) 다시 실행된다.
# 러너는 재실행하면 이 판정대로 곧장 진행한다(유료 호출 포함). 이 미리 보기는 같은 판정 함수를 호출만 해서 '지금 재실행하면 일어날 일'을 먼저 보여 준다 —
# 판정을 바꾸거나 새 상태를 만들지 않고, 의미가 같은 변경인지도 판단하지 않는다(원문으로 되돌리면 지문이 다시 맞는다). 쓰는 것은 계약 렌더링 파생물(.unit-contract/)과
# live.log 의 출력 사본, 실행 동안의 러너 락뿐이다. worktree 부트스트랩·안전 게이트 복사·run-state 기록은 하지 않는다.
# run-state 가 DONE 이면 일반 재실행은 재개 지점 결정에서 곧장 끝난다(합의·unit 을 다시 보지 않는다). 그 동작은 그대로 두고, 여기서는 아래 판정이
# '재실행하면 일어날 일'이 아니라 '문서 변경의 잠재적 영향'임을 구분해 알린다.
rebind_check_report() { # → stdout: 재결속 대상 버전이 이 피처의 기록 형식을 그대로 읽는가. 기록을 고치거나 변환하지 않고, 낡아서 다시 돌 완료는 형식의 문제가 아니다
  local rejected="" file key why pending rc record dir records
  rebind_reject() { rejected="$rejected$1"$'\t'"$2"$'\n'; }
  rebind_format() { # file 까닭 jq-조건 [jq 인자...] — 없는 기록은 통과다
    local record="$1" reason="$2" filter="$3"; shift 3
    [ -e "$record" ] || [ -L "$record" ] || return 0
    jq -es "$@" "length == 1 and (.[0] | type == \"object\" and ($filter))" "$record" >/dev/null 2>&1 || rebind_reject "$record" "$reason"
  }
  rebind_attempt_record() { # 살아 있는·보관한 시도 기록 — 이름이 정하는 형식으로 읽는다. 없는 기록은 통과, 판정이 없는 이름은 지원하지 않는다
    local record="$1" tree
    [ -e "$record" ] || [ -L "$record" ] || return 0
    if [ -L "$record" ] || [ ! -f "$record" ]; then rebind_reject "$record" "시도 기록이 일반 파일이 아니다"; return 0; fi
    case "${record##*/}" in
      done.json) rebind_format "$record" "완료 기록 형식 $UNIT_DONE_VERSION 이 아니다" '.version == $v and (.unit_id | type) == "string"' --argjson v "$UNIT_DONE_VERSION" ;;
      done-tree.json) rebind_format "$record" "완료 tree 기록 형식 1 이 아니다" '.version == 1 and (.unit_id | type) == "string" and (.completed_at | type) == "string" and (.tree | type == "string" and test("^[0-9a-f]{40,64}$"))' ;;
      worker-result.json|test-fix-[0-9][0-9]-result.json) worker_result_valid "$record" || rebind_reject "$record" "워커 시도의 결과 형식이 아니다" ;;
      before.tree|new.tree|worker-before.tree|worker-after.tree|test-fix-[0-9][0-9]-before.tree|test-fix-[0-9][0-9]-after.tree)
        tree="$(cat "$record" 2>/dev/null)" && [[ "$tree" =~ ^[0-9a-f]{40,64}$ ]] || rebind_reject "$record" "워커 시도의 tree 기록이 tree id 가 아니다" ;;
      accepted-worker|accepted-test-fix-[0-9][0-9])
        awk -F: 'NR==1 {valid=($0 ~ /^[0-9a-f]+$/ && length($0)==64)}
          NR==2 {valid=(valid && $1=="answered-gap" && $2 ~ /^[a-zA-Z0-9_-]+$/ && $3 ~ /^[0-9a-f]+$/ && length($3)==64 &&
            (NF==3 || (NF==4 && $4 ~ /^(worker|test-fix-[0-9][0-9])$/)))}
          END {exit !(valid && NR<=2)}' "$record" 2>/dev/null || rebind_reject "$record" "워커 시도의 수용 표식 형식이 아니다" ;;
      *) rebind_reject "$record" "이 버전에 판정이 없는 시도 기록이다" ;;
    esac
  }
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  source "$SKILL_DIR/scripts/worker-invoke.sh"

  binding_read "$ROOT" || rebind_reject "$BINDING_SOURCE" "결속 형식 $BINDING_VERSION 이 아니다"
  rebind_format "$STATE" "run-state 형식 1 이 아니다" '.version == 1 and (.stage | type) == "string" and (.status | type) == "string"'

  rebind_format "$CONTRACT_STATE" "계약 상태 형식 1 이 아니다" '.version == 1 and (.journal.lines | type) == "number" and (.journal.prefix_sha256 | type) == "string"'
  if contract_legacy_detected; then rebind_reject "$WORK_DIR" "이 버전이 읽지 않는 구 Markdown 계약이다"; fi
  if [ -f "$CONTRACT_FILE" ]; then
    pending="$(contract_state_get '.pending != null')" || pending=""
    [ "$pending" = true ] || [ "$(contract_file_sha "$CONTRACT_FILE")" = "$(contract_state_get '.canonical_sha256 // ""')" ] || rebind_reject "$CONTRACT_FILE" "마지막으로 수용한 sha 와 다르다"
    rc=0; contract_stage_gate "$(contract_stage)" "$CONTRACT_FEATURE_ID" || rc=$?
    [ "$rc" = 0 ] || rebind_reject "$CONTRACT_FILE" "이 버전의 계약 검사를 통과하지 못했다: ${CONTRACT_GATE_DETAIL:-검사를 실행하지 못했다}"
  fi
  if [ -f "$DECISIONS_JOURNAL" ] || [ "$(contract_state_get '.journal.lines')" != 0 ]; then
    feature_contract journal --view all --ledger-lines "$(contract_state_get '.journal.lines')" --ledger-sha "$(contract_state_get '.journal.prefix_sha256')" "$DECISIONS_JOURNAL" >/dev/null \
      || rebind_reject "$DECISIONS_JOURNAL" "기록된 원장 앞부분과 다르거나 읽을 수 없는 줄이 있다"
  fi

  [ ! -e "$(units_manifest_file)" ] || units_manifest_valid_file "$(units_manifest_file)" || rebind_reject "$(units_manifest_file)" "unit 목록 형식 $UNITS_MANIFEST_VERSION 이 아니다"
  [ ! -e "$(feature_scope_file)" ] || feature_scope_valid || rebind_reject "$(feature_scope_file)" "범위 형식 $FEATURE_SCOPE_VERSION 이 아니다"
  for file in "$WORK_DIR"/units/*/; do
    [ -d "$file" ] || continue
    file="${file%/}"
    [ ! -L "$file" ] || rebind_reject "$file" "시도 기록 위치가 심볼릭 링크다"
    rebind_format "$file/contract/contract.json" "계약 기준 형식 $UNIT_CONTRACT_VERSION 이 아니다" '.version == $v' --argjson v "$UNIT_CONTRACT_VERSION"
    rebind_format "$file/context-updates.json" "문맥 갱신 형식 $IMPL_CONTEXT_VERSION 이 아니다" '.version == $v' --argjson v "$IMPL_CONTEXT_VERSION"
    rebind_format "$file/worker-contract.json" "워커 턴의 계약 기록을 읽을 수 없다" '(.fingerprint | type) == "string"'
    rebind_format "$file/worker-rerun-owed.json" "재실행 의무 기록 형식 1 이 아니다" '.version == 1'
    for record in "$file"/{done,done-tree}.json "$file"/{worker,test-fix-[0-9][0-9]}-result.json "$file"/before.tree "$file"/{worker,test-fix-[0-9][0-9]}-{before,after}.tree; do
      rebind_attempt_record "$record"
    done
  done
  # 복구가 옮기거나 베껴 둔 시도 기록 — 교체·해제된 세대의 것까지 본다. 게시 전에 끊긴 staging·임시 파일은 기록이 아니다
  for dir in "$WORK_DIR/recovery" "$WORK_DIR/recovery/approved" "$WORK_DIR"/recovery/approved/* "$WORK_DIR"/recovery/approved/*/results; do
    [ ! -L "$dir" ] || rebind_reject "$dir" "시도 기록 보관 위치가 심볼릭 링크다"
  done
  for dir in "$WORK_DIR"/recovery/approved/*/results; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    records="$(find "$dir" -mindepth 1)" || { rebind_reject "$dir" "시도 기록 보관 위치를 읽을 수 없다"; continue; }
    while IFS= read -r record; do
      [ -n "$record" ] || continue
      if [ -L "$record" ]; then rebind_reject "$record" "시도 기록 보관 위치가 심볼릭 링크다"; continue; fi
      case "${record#"$dir"/}" in
        */answer-staging.*|*/initial-staging.*|*/accepted-*.??????) ;;
        */retired/*|*/late-retired/*|*/unused-before.*/*|*/late-unused.*/*|*/discarded/*/*) rebind_attempt_record "$record" ;;
        */done.json|*/done-tree.json|*/before.tree|*/worker-before.tree|*/worker-after.tree|*/worker-result.json|*/test-fix-[0-9][0-9]-*|*/accepted-*)
          rebind_attempt_record "$record" ;;
      esac
    done <<< "$records"
  done

  rc=0; why="$(chain_recovery_supersede_open)" || rc=$?
  [ "$rc" != 2 ] || rebind_reject "$WORK_DIR/recovery/supersede" "복구 세대 교체 저널을 읽을 수 없다"
  if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then
    if ! chain_recovery_read_active >/dev/null || ! why="$(chain_recovery_status)" || [ "$(jq -r .status <<< "$why")" = INDETERMINATE ]; then
      rebind_reject "$WORK_DIR/recovery/active.json" "활성 복구 세대를 이 버전이 판정하지 못한다"
    fi
  elif [ "$rc" = 1 ]; then
    for file in "$WORK_DIR"/recovery/approved/*/started; do
      [ -e "$file" ] || [ -L "$file" ] || continue
      chain_recovery_generation_closed "${file%/started}" || rebind_reject "$file" "끝나지 않은 복구 세대인데 활성 기록이 없다"
    done
  fi

  for file in "$(native_pending_file)" "$(native_dir)"/requests/*.json; do
    rebind_format "${file#"$ROOT"/}" "native 요청 형식 $NATIVE_REQUEST_VERSION 이 아니다" '.version == $v and (.request_id | type) == "string"' --argjson v "$NATIVE_REQUEST_VERSION"
  done
  for file in "$WORK_DIR"/.session-*.native.json; do
    key="${file##*/.session-}"; key="${key%.native.json}"
    rebind_format "$file" "native 세션 원장 형식 $NATIVE_SESSION_LEDGER_VERSION 이 아니다" '.version == $v and .key == $key and (.role | type) == "string" and .backend == "claude_native" and (.agent_id | type == "string" and length > 0) and (.parent_session_id | type == "string" and length > 0)' \
      --argjson v "$NATIVE_SESSION_LEDGER_VERSION" --arg key "$key"
  done
  # 저널의 전제(모델·규칙 지문)는 다음 워커 호출의 게이트가 본다 — 여기서는 형식뿐이다
  rebind_format "$WORK_DIR/worker-session.json" "워커 세션 저널 형식 $WORKER_SESSION_VERSION 이 아니다" '.version == $v' --argjson v "$WORKER_SESSION_VERSION"
  [ ! -e "$WORK_DIR/worker-handoff.json" ] || worker_handoff_valid_file "$WORK_DIR/worker-handoff.json" || rebind_reject "$WORK_DIR/worker-handoff.json" "세션 이관 기록의 형식이 다르다"
  for file in "$WORK_DIR"/.session-*.codex.json; do
    key="${file##*/.session-}"; key="${key%.codex.json}"
    rebind_format "$file" "codex 세션 원장 형식이 아니다" '.version == (if .backend == "app_server" then $app else $exec end) and .key == $key and (.role | type) == "string" and .cli == "codex" and (.thread_id | type == "string" and length > 0)' \
      --argjson app "$CODEX_APP_LEDGER_VERSION" --argjson exec "$CODEX_SESSION_LEDGER_VERSION" --arg key "$key"
  done
  for file in "$WORK_DIR"/.session-*.codex-turn.json; do
    rebind_format "$file" "Codex 호출 기록 형식 $CODEX_APP_RECORD_VERSION 이 아니다" '.version == $v and (.state | type) == "string"' --argjson v "$CODEX_APP_RECORD_VERSION"
  done
  printf '%s' "$rejected" | jq -Rn --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" '[inputs | split("\t") | {record: .[0], reason: .[1]}] as $u
    | {version: $v, verdict: "REBIND_CHECK", rebind_check: {compatible: ($u == []), unsupported: $u}}'
}
if [ "$CONTRACT_IMPACT" = 1 ]; then
  CONTRACT_FEATURE_ID="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
  if [ -n "$BINDING_REBIND_CHECK" ]; then
    if [ "$COST_REPORT_JSON" = 1 ]; then rebind_check_report >&3; else rebind_check_report; fi
    exit 0
  fi
  # 미리 보기는 G0 보다 앞이다 — 끝나지 않은 적용·보관·복원의 중간 상태를 계획으로 보이지 않고, 복구도 하지 않는다(복구는 일반 실행의 G0)
  for impact_txn in "$CONTRACT_CHANGE_TXN" "$CONTRACT_CHANGE_HOLD_TXN" "$CONTRACT_CHANGE_RESTORE_TXN"; do
    [ -f "$impact_txn" ] || continue
    impact_detail="끝나지 않은 계약 변경 기록($ROOT/$impact_txn)이 있다 — 미리 보기는 그 중간 상태로 계획하지 않고 복구도 하지 않는다. 일반 실행이 계획 전에 기록대로 마저 한다(G0). 그 뒤 --contract-impact 로 다시 본다"
    [ "$COST_REPORT_JSON" != 1 ] || jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --arg d "$impact_detail" '{version:$v, verdict:"INTERRUPTED", reason:"CONTRACT_CHANGE_INTERRUPTED", detail:$d}' >&3
    stop_need_user CONTRACT_CHANGE_INTERRUPTED "$impact_detail"
  done
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  impact_supersede_rc=0; impact_supersede_id="$(chain_recovery_supersede_open)" || impact_supersede_rc=$?   # 해제 도중 중단되면 활성 기록이 이미 없을 수 있다
  if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ] || [ "$impact_supersede_rc" != 1 ]; then
    source "$SKILL_DIR/scripts/worker-session.sh"
    if ! chain_status="$(chain_recovery_status)"; then
      # 세대를 검증하지 못하면 읽을 판정 기록이 없다 — 다음 실행의 같은 가드가 낼 판정을 그대로 보인다
      if [ "$impact_supersede_rc" = 2 ]; then recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede"
      elif [ "$impact_supersede_rc" = 0 ]; then recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede/$impact_supersede_id/journal.json"
      elif ! chain_recovery_read_active >/dev/null; then recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_INVALID "$WORK_DIR/recovery/active.json" "$WORK_DIR/recovery/approved"; fi
      chain_status="$(jq -c --argjson verdict "${FEATURE_RESULT_RECOVERY:-null}" '. + {verdict:$verdict, next_action:($verdict.next_action // null)}' <<< '{"status":"INDETERMINATE","next_role":"none","cost":"UNKNOWN","state":"STALE","verdict":null,"next_command":null,"condition":"활성 복구 기록을 검증할 수 없습니다. 기록을 활성화 때의 상태로 복원해야 합니다."}')"
    fi
    if [ "$COST_REPORT_JSON" = 1 ]; then
      jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --argjson rec "$chain_status"         '{version:$v, verdict:"RECOVERY_ACTIVE", chain_recovery:$rec}' >&3
    else
      printf '%s\n' "■■ 활성 사슬 복구(조회 전용)" "$chain_status"
      jq -r '"  상태: \(.state)", "  판정: \(.verdict | if . == null then "없음" else "\(.verdict) (\(.reason), unit \(.unit), \(.phase))" end)",
        "  다음 명령: \(.next_command // "없음")", "  조건: \(.condition // "없음")",
        ((.replan, .release) | select(.id != null) | "  \(.plan.kind) 계획 \(.id): 워커 턴 최대 \(.max_worker_turns)회 — \(.units | map("\(.id) \(.effect)(\(.reason))") | join(", "))")' <<< "$chain_status"
    fi
    exit 0
  fi
  impact_rc=0; contract_change_plan_resolved include || impact_rc=$?
  # A chain already stopped under its accepted contract can be planned
  # without any new draft or agreement call. No approval is consumed by this preview.
  impact_chain=""; impact_chain_rc=2   # 0 복구 계획 / 1 계획이 막힌 까닭 / 2 복구할 것이 없음
  if [ "$impact_rc" = 10 ] && [ -f "$UNITS_MANIFEST_LOCK" ] && [ -f "$FEATURE_SCOPE_LOCK" ]; then
    impact_chain_rc=0; impact_chain="$(chain_recovery_plan)" || impact_chain_rc=$?
  fi
  if [ "$COST_REPORT_JSON" = 1 ]; then
    case "$impact_rc" in
      0) [ "$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")" = DEFER ] || contract_change_plan_keep > /dev/null || exit 1
         cat "$CONTRACT_CHANGE_PLAN" >&3; contract_change_plan_drop; exit 0;;
      10)
        if [ "$impact_chain_rc" = 0 ]; then
          jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" \
             --argjson plan "$impact_chain" --arg id "$(printf '%s\n' "$impact_chain" | sha256_stdin)" \
             '{version:$v, verdict:"NO_CANDIDATE", chain_recovery:({plan_id:$id, plan:$plan} + (if $plan.version == 2 then
                {state:"RELEASED", condition:"해제된 복구 세대의 재검증 의무가 남아 있습니다. 계약을 바꿀 것이 있으면 먼저 바꾸고, 이어 가려면 사용자가 승인한 plan_id 한 줄을 .claude/ALLOW_CHAIN_RECOVERY 에 쓴 뒤 일반 실행합니다."} else {} end))}' >&3
        elif [ "$impact_chain_rc" = 1 ]; then
          jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --argjson blocked "$impact_chain" \
             '{version:$v, verdict:"NO_CANDIDATE", chain_recovery:{blocked:$blocked}}' >&3
        else
          jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" '{version:$v, verdict:"NO_CANDIDATE"}' >&3
        fi
        exit 0;;
      *) fail_known "변경 계획을 계산하지 못함: $CONTRACT_CHANGE_DETAIL";;
    esac
  fi
  contract_impact_report
  # 변경 계획은 후보가 있을 때만 정본 기준 보고와 미수용 초안 기준 보고 사이에 낸다(초안 기준 절은 끝까지가 '수용 뒤 판정'과 같아야 한다)
  case "$impact_rc" in
    0) [ "$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")" = DEFER ] || contract_change_plan_keep > /dev/null || exit 1
       echo "■■ 변경 계획(수용 전 게이트가 쓰는 같은 판정 — --json 으로 기계 판독용 출력)"
       contract_change_plan_text "$CONTRACT_CHANGE_PLAN"
       case "$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")" in
         APPROVAL_REQUIRED|UNKNOWN) echo "  적용(사용자 승인 뒤에만, .claude/ALLOW_CONTRACT_CHANGE 에 계획 ID): bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --contract-change-apply $(jq -r '.plan_id' "$CONTRACT_CHANGE_PLAN")";;
       esac
       contract_change_plan_drop;;
    10) case "$impact_chain_rc" in
          0) echo "■■ 사슬 복구 계획 $(printf '%s\n' "$impact_chain" | sha256_stdin) (승인 뒤에만 적용)"; printf '%s\n' "$impact_chain";;
          1) echo "■■ $(chain_recovery_blocked_text "$impact_chain")";;
        esac;;
    *) echo "■■ 변경 계획: 계산하지 못함 — $CONTRACT_CHANGE_DETAIL";;
  esac
  if doc_gap_pending && impact_gap_target="$(contract_doc_gap_supersede_target)"; then
    echo "■■ 대기 중인 DOC_GAP 체크포인트($(doc_gap_next_step)) — 파일을 옮기지 않고 닫기(사용자 승인 뒤에만, .claude/ALLOW_CONTRACT_CHANGE 에 아래 대상): bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --supersede-doc-gap $impact_gap_target"
  fi
  # 초안에서 구체화된 대상을 수용 전에 찾는다. 초안도 용어 파일도 없으면 새로 찾을 것이 없어 산출물을 만들지 않는다. 초안 기준 절은 끝까지가 '수용 뒤 판정'이라 그 앞에 둔다
  if [ -f "$CONTRACT_DRAFT" ] || [ -f "$CONTRACT_EVIDENCE_TERMS_FILE" ]; then echo "$(contract_evidence_hint)"; fi
  contract_impact_draft_report
  exit 0
fi

# ---------- 중단된 세대 교체: 조회가 아닌 모든 실행이 락을 잡자마자, 완료 재사용·계약 변경 권한을 쓰기 전에 같은 기록으로 마저 끝낸다 ----------
if [ -e "$WORK_DIR/recovery/supersede" ] || [ -L "$WORK_DIR/recovery/supersede" ]; then
  CONTRACT_FEATURE_ID="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  source "$SKILL_DIR/scripts/worker-session.sh"
  supersede_rc=0; supersede_id="$(chain_recovery_supersede_open)" || supersede_rc=$?
  if [ "$supersede_rc" = 0 ]; then chain_recovery_supersede_resume "$supersede_id" || supersede_rc=2; fi
  if [ "$supersede_rc" = 2 ]; then
    recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede${supersede_id:+/$supersede_id/journal.json}"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "중단된 복구 세대 교체를 마저 끝낼 수 없습니다. 완료 재사용·계약 변경·워커 호출을 하지 않았고 기록은 그대로입니다. 승인 소비만 남은 교체는 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 그 후속 ID 한 줄이 있어야 끝납니다. $(chain_recovery_verdict_text)"
  fi
  CHAIN_RECOVERY_PLAN=""; CHAIN_RECOVERY_ID=""
fi

if [ "$NEW" = 1 ]; then
  # 이전 산출물은 삭제하지 않고 archive/ 로 이동 (rm 금지)
  archive_name="$ARCHIVE_NAME"
  archive_dir="$WORK_DIR/archive/$archive_name"
  moved=0
  for item in "$WORK_DIR"/* "$WORK_DIR"/.session-* "$WORK_DIR"/.unit-contract; do   # .unit-contract = unit 계약 렌더링(파생물) — 이전 피처 것이 남지 않게 함께 옮긴다
    [ -e "$item" ] || continue
    case "$(basename "$item")" in archive|live.log|feature.json|runtime.json) continue;; esac   # feature.json·runtime.json 은 worktree 자체의 기록과 런타임 결속 — 피처 재시작에도 남긴다
    mkdir -p "$archive_dir"; mv "$item" "$archive_dir/"; moved=1
  done
  [ "$moved" = 1 ] && log "이전 산출물 → $archive_dir"
  record_parent_session
  TEST_RETRIES=0; STALE_COUNT=0; FAST_CHECK_RETRIES=0; RUN_STATE_LOADED=1   # --new: 새 피처의 누적 값은 0 이다
  write_state preflight RUNNING "" ""
fi

# ---------- G0·G1: 계약 정본·원장·초안 (scripts/lib/contract/feature-contract.sh — 모델 호출 0회) ----------
# 러너 락 뒤다 — 수용 쓰기가 동시 실행과 겹치지 않는다. 순서: Rust 런타임 검증 → legacy 감지 → 수용 marker 복구 → 정본 sha → request.txt sha → 원장 ledger → 초안 수용.
CONTRACT_FEATURE_ID="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
export CONTRACT_FEATURE_ID   # 하위 합의 루프가 같은 id 로 게이트를 본다
contract_feature_id_required() {
  [ -n "$CONTRACT_FEATURE_ID" ] || env_error "피처 id 를 알 수 없다 — 계약의 feature_id 를 대조하려면 --feature <id> 로 실행한다($WORK_DIR/feature.json 도 없다)"
}
runtime_artifact_verify "$SKILL_DIR/bin" || env_error "RUNTIME_ARTIFACT_INVALID: $RUNTIME_ARTIFACT_DETAIL — $(runtime_repair_hint)"
. "$SKILL_DIR/scripts/lib/watch-register.sh" && watch_register_run || true
contract_legacy_detected && stop_need_user LEGACY_FEATURE_CONTRACT "$ROOT/$WORK_DIR 에 구 Markdown 계약 문서(contract_legacy_detected 의 감지 목록)가 있고 계약 정본($CONTRACT_FILE)·초안($CONTRACT_DRAFT)이 없다 — 이 런타임은 구 피처를 이어 가지 않는다(자동 변환·승계 없음). 이전 런타임으로 끝내거나, --new 로 산출물을 archive 하고 request.txt + contract-draft.toon 으로 새로 시작한다"
contract_rc=0; contract_pending_recover || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) stop_need_user CONTRACT_TAMPERED "$CONTRACT_GATE_DETAIL — 정본($ROOT/$CONTRACT_FILE)을 수용 전후 중 하나로 되돌리고 재실행한다. 자동 복구 없음";;
  3) stop_need_user DECISION_JOURNAL_TAMPERED "사용자 결정 원장($ROOT/$DECISIONS_JOURNAL)의 기록된 앞부분이 바뀌었다(append-only): $CONTRACT_GATE_DETAIL — 바뀐 줄을 되돌린 뒤 재실행하면 중단된 수용을 마저 끝낸다. 자동 복구 없음";;
  *) env_error "계약 수용 marker 복구 실패($CONTRACT_STATE)";;
esac
[ "$(contract_file_sha "$CONTRACT_FILE")" = "$(contract_state_get '.canonical_sha256 // ""')" ] \
  || stop_need_user CONTRACT_TAMPERED "계약 정본($ROOT/$CONTRACT_FILE)이 마지막으로 수용한 sha($(contract_state_get '.canonical_sha256 // "없음"'))와 다르다 — 정본은 초안 수용(contract-draft.toon)으로만 바꾼다. 수용한 바이트로 되돌린 뒤 재실행한다(--contract-draft 로 초안을 받아 같은 변경을 다시 넣을 수 있다). 자동 원복 없음"
contract_request_sha="$(contract_state_get '.request_txt_sha256 // ""')"
[ -z "$contract_request_sha" ] || [ "$(contract_file_sha "$CONTRACT_REQUEST_TXT")" = "$contract_request_sha" ] \
  || stop_need_user REQUEST_SOURCE_CHANGED "사용자 요구 원문($ROOT/$CONTRACT_REQUEST_TXT)이 수용 때 기록한 sha 와 다르다 — request.txt 는 최초 1회 뒤 불변이다. 원문으로 되돌리고, 요구 변경은 사용자 결정(decisions.jsonl, scope=design) + 초안의 amendment 로 한다"
# 중단된 계약 변경 적용의 복구 → 승인된 적용(--contract-change-apply) → 수용 전 게이트. 모두 원장 동기화·초안 수용보다 먼저다(scripts/contract-change.sh).
contract_rc=0; contract_change_recover || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL";;   # 되돌릴 대상·방법은 멈춘 기록(적용·보관·복원)마다 detail 이 말한다
  *) env_error "계약 변경 적용 기록 복구 실패($CONTRACT_CHANGE_TXN)";;
esac
# 승인된 lock 재확정 기록은 범위 확장 사슬의 근거다 — 비었거나 깨졌으면 답 수리·워커 진입 전에 멈춘다
contract_rc=0; contract_change_rebase_check || contract_rc=$?
[ "$contract_rc" = 0 ] || stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL"
# If an active recovery lost its pointer, old completed units cannot regain
# authority just because the ordinary execution path sees no active.json.
if unit_recovery_records_present && [ ! -e "$WORK_DIR/recovery/active.json" ] &&
    [ ! -L "$WORK_DIR/recovery/active.json" ]; then
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  chain_recovery_open_obligations >/dev/null || {
    recovery_guard_publish BLOCKED_UNSAFE OBLIGATIONS_UNREADABLE "$WORK_DIR/recovery/approved" "$WORK_DIR/recovery/obligations"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "해제된 복구의 재검증 의무를 읽을 수 없습니다. 이전 완료를 재사용하지 않았고 작업과 기록을 보존했습니다."
  }
  for started in "$WORK_DIR"/recovery/approved/*/started; do
    [ -e "$started" ] || [ -L "$started" ] || continue
    ! chain_recovery_generation_closed "${started%/started}" || continue
    recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_MISSING "$started" "$WORK_DIR/recovery/active.json"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "미종결 사슬 복구의 활성 기록이 없습니다. 이전 완료를 재사용하지 않았고 작업과 복구 기록을 보존했습니다."
  done
fi
if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  source "$SKILL_DIR/scripts/worker-session.sh"
  CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || {
    CHAIN_RECOVERY_PLAN=""
    recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_INVALID "$WORK_DIR/recovery/active.json" "$WORK_DIR/recovery/approved"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "활성 사슬 복구 기록을 검증할 수 없습니다. 아무 단계도 재호출하지 않았습니다."
  }
  CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)"
  chain_recovery_finish_activation || {
    chain_recovery_stop_verdict "" 1 APPROVAL_MISMATCH "$(chain_recovery_result_dir)/started" "$(chain_recovery_result_dir)/approval.receipt"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "활성 복구의 승인 기록을 마저 확정할 수 없습니다. 작업은 그대로입니다."
  }
  chain_recovery_gap_publish_finish || {
    chain_recovery_stop_verdict "" 1 GAP_EVIDENCE_MISMATCH "$DOC_GAP_RESUME" "$(chain_recovery_result_dir)"
    stop_need_user WORKER_OUTCOME_UNCERTAIN "중단된 복구 질문의 발행 근거를 확인하거나 저장할 수 없습니다. 작업과 기록은 그대로이며 워커를 다시 부르지 않았습니다."
  }
  if [ "$(doc_gap_next_step)" = WAITING_USER ] && chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" &&
      ! chain_recovery_gap_permitted; then
    chain_recovery_restore_gap_witness || true
  fi
  if chain_recovery_gap_permitted; then
    CHAIN_RECOVERY_GAP_VALIDATED=1
    if [ "$(doc_gap_next_step)" = WORKER_PENDING ]; then
      chain_recovery_gap_accept_binding || {
        chain_recovery_stop_verdict "" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME" "$CONTRACT_FILE"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인된 DOC_GAP 수리 근거가 현재 복구와 다릅니다."
      }
    fi
  else
    if pending_gap_unit="$(chain_recovery_gap_undeliverable)"; then
      chain_recovery_stop_verdict "$pending_gap_unit" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인된 복구 질문을 원래 워커 대화에 보낼 근거가 일치하지 않습니다. 워커를 부르지 않았습니다."
    fi
    recovery_rc=0; chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || recovery_rc=$?
    if [ "$recovery_rc" != 0 ]; then
      chain_recovery_stop_verdict "" "$recovery_rc" APPROVED_INPUTS_CHANGED "$(chain_recovery_result_dir)/plan.json" "$CONTRACT_FILE" "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인한 계약·범위·index가 달라졌고 현재 DOC_GAP의 범위 안에서 승인된 변경으로 확인되지 않습니다. 아무 단계도 재호출하지 않았습니다."
    fi
  fi
  # 승인된 후속·해제 세대로의 교체는 일반 실행에서만 시작한다
  if [ -z "$RECORD_DECISION_INPUT$CONTRACT_CHANGE_APPLY$CONTRACT_CHANGE_RESTORE" ] && [ "$SUPERSEDE_DOC_GAP$CONTRACT_CHANGE_HOLD$FINALIZE" = 000 ]; then
    supersede_rc=0; chain_recovery_apply_replan || supersede_rc=$?
    case "$supersede_rc" in
      0) ;;
      3)
        CHAIN_RECOVERY_PLAN=""; CHAIN_RECOVERY_ID=""
        if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then
          CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || {
            CHAIN_RECOVERY_PLAN=""
            recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_INVALID "$WORK_DIR/recovery/active.json" "$WORK_DIR/recovery/approved"
            stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "교체한 복구 세대의 기록을 검증할 수 없습니다. 아무 단계도 재호출하지 않았습니다."
          }
          CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)"
        fi;;
      *)
        recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "복구 세대 교체를 끝내지 못했습니다. 다음 실행이 같은 기록으로 이어 갑니다. $(chain_recovery_verdict_text)";;
    esac
  fi
  cancel_rc=0; [ -z "$CHAIN_RECOVERY_PLAN" ] || chain_recovery_cancel_if_requested || cancel_rc=$?
  case "$cancel_rc" in
    0) ;;
    2) chain_recovery_stop_verdict "" 1 RECOVERY_CANCELLED "$(chain_recovery_result_dir)/cancelled.json";;
    3) chain_recovery_stop_verdict "" 1 NATIVE_REQUEST_PENDING "$(native_pending_file)";;
    *) chain_recovery_stop_verdict "" 1 CANCEL_APPROVAL_MISMATCH "$(chain_recovery_result_dir)/cancelled.json";;
  esac
  case "$cancel_rc" in
    0) ;;
    2) stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 $CHAIN_RECOVERY_ID 취소: 기존 코드·부분 결과·증거는 그대로입니다. 취소 뒤 같은 입력으로 복구를 이어가려면 --contract-impact 에 표시된 새 재개 승인 ID를 .claude/ALLOW_CHAIN_RECOVERY에 기록한 뒤 일반 실행합니다. 자동 재실행하지 않습니다.";;
    3) stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 $CHAIN_RECOVERY_ID 취소 대기: 아직 처리 중인 native 요청이 있습니다. 기존 요청을 확인하기 전에는 취소나 재호출을 하지 않습니다.";;
    *) stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "현재 사슬 복구와 일치하지 않는 취소 승인입니다. 소스 및 증거는 그대로입니다.";;
  esac
fi
# 러너가 만든 체크포인트의 이동·삭제(증거는 남았는데 파일이 없음)는 최초 실행으로 보지 않는다
contract_checkpoint_integrity || stop_need_user "$CONTRACT_CHANGE_REASON" "$CONTRACT_CHANGE_DETAIL"
if [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then
  contract_rc=0; contract_change_hold || contract_rc=$?
  case "$contract_rc" in
    0) log "CONTRACT_CHANGE_HELD: $CONTRACT_CHANGE_DETAIL"; feature_result_block 0 CONTRACT_CHANGE_HELD "" "$CONTRACT_CHANGE_DETAIL"; exit 0;;
    1) [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] || stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL"   # 보관을 시작한 뒤 멈췄다 — 기록이 남는다
       fail_known "--contract-change-hold: $CONTRACT_CHANGE_DETAIL (아무것도 바꾸지 않았다)";;
    *) env_error "변경 후보 보관 실패($ROOT/$CONTRACT_CHANGE_DIR/held/)";;
  esac
fi
if [ -n "$CONTRACT_CHANGE_RESTORE" ]; then
  contract_rc=0; contract_change_restore "$CONTRACT_CHANGE_RESTORE" || contract_rc=$?
  case "$contract_rc" in
    0) log "CONTRACT_CHANGE_RESTORED: $CONTRACT_CHANGE_DETAIL"; feature_result_block 0 CONTRACT_CHANGE_RESTORED "" "$CONTRACT_CHANGE_DETAIL"; exit 0;;
    1) [ ! -f "$CONTRACT_CHANGE_RESTORE_TXN" ] || stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL"   # 복원을 시작한 뒤 멈췄다 — 기록이 남는다
       fail_known "--contract-change-restore: $CONTRACT_CHANGE_DETAIL (아무것도 바꾸지 않았다)";;
    *) env_error "보관본 복원 실패($CONTRACT_CHANGE_RESTORE)";;
  esac
fi
if [ "$SUPERSEDE_DOC_GAP" = 1 ]; then
  contract_rc=0; contract_doc_gap_supersede "$SUPERSEDE_DOC_GAP_TARGET" || contract_rc=$?
  case "$contract_rc" in
    0) CONTRACT_CHANGE_DETAIL="$CONTRACT_CHANGE_DETAIL. $(contract_next_step)"
       log "DOC_GAP_SUPERSEDED: $CONTRACT_CHANGE_DETAIL"; feature_result_block 0 DOC_GAP_SUPERSEDED "" "$CONTRACT_CHANGE_DETAIL"; exit 0;;
    1) if [ "$CONTRACT_CHANGE_REASON" = CONTRACT_CHANGE_APPROVAL_REQUIRED ]; then
         stop_need_user "$CONTRACT_CHANGE_REASON" "$CONTRACT_CHANGE_DETAIL"
       fi
       fail_known "--supersede-doc-gap: $CONTRACT_CHANGE_DETAIL (아무것도 바꾸지 않았다)";;
    *) env_error "DOC_GAP 체크포인트 갱신 실패($DOC_GAP_RESUME)";;
  esac
fi
if [ -n "$CONTRACT_CHANGE_APPLY" ]; then
  contract_feature_id_required
  contract_rc=0; contract_change_apply "$CONTRACT_CHANGE_APPLY" || contract_rc=$?
  case "$contract_rc" in
    0) log "CONTRACT_CHANGE_APPLIED: 계획 $CONTRACT_CHANGE_APPLY — 정본 sha $(contract_file_sha "$CONTRACT_FILE" | cut -c1-12), 기록 $ROOT/$CONTRACT_CHANGE_DIR/applied/$CONTRACT_CHANGE_APPLY/ (모델 호출 0회)"
       # 문구 필드만 바뀐 재실행 unit(DEC-011)은 일반 실행 전에 사용자가 영향 없음으로 확정하면 워커 없이 재검증으로 유지할 수 있다 — 승인 계획에 적힌 판정을 그대로 알린다
       cc_text_only="$(jq -r '[.effects.units_rerun_fields[]? | select(.text_only) | .id] | join(", ")' "$CONTRACT_CHANGE_DIR/applied/$CONTRACT_CHANGE_APPLY/plan.json" 2>/dev/null || true)"
       cc_next="승인된 계획 $CONTRACT_CHANGE_APPLY 를 적용했다. 다음: 옵션 없는 일반 실행이 계획에 적힌 재합의·unit 재실행·리뷰를 기존 게이트로 진행한다"
       [ -z "$cc_text_only" ] || cc_next="$cc_next. 재실행 unit 가운데 문구 필드만 바뀐 unit($cc_text_only)은 워커 없이 유지할 수 있다: 일반 실행 전에 --contract-impact 가 보여 주는 답 템플릿(target_fingerprint 포함)으로 $ROOT/$UNIT_CONTRACT_IMPACT_FILE 을 쓰고 사용자가 영향 없다고 확정한 unit 을 unaffected_units 에 넣는다 — 그 unit 은 워커 없이 unit 검사·targeted test 를 다시 돌려 통과할 때만 완료를 유지하고, 넣지 않거나 실패하면 종전대로 워커로 다시 돈다"
       cc_next="$cc_next. $(contract_next_step)"
       feature_result_block 0 CONTRACT_CHANGE_APPLIED "" "$cc_next"; exit 0;;
    1) stop_need_user "${CONTRACT_CHANGE_REASON:-CONTRACT_CHANGE_PLAN_STALE}" "$CONTRACT_CHANGE_DETAIL";;
    3) stop_need_user CONTRACT_PREFLIGHT_ERROR "프로젝트 계약 preflight 를 끝까지 실행하지 못해 계획 $CONTRACT_CHANGE_APPLY 를 적용하지 않았다(정본·원장·요청 불변, 자동 원복 없음): $CONTRACT_CHANGE_DETAIL. 원인을 고친 뒤 같은 명령을 다시 실행";;
    *) env_error "계약 변경 적용 실패(계획 $CONTRACT_CHANGE_APPLY) — 기록 $ROOT/$CONTRACT_CHANGE_TXN 이 남았으면 다음 실행이 복구한다";;
  esac
fi
[ ! -f "$CONTRACT_DRAFT" ] || contract_feature_id_required   # 종전과 같이 초안이 있을 때만 피처 id 가 필요하다
contract_rc=0; contract_change_gate "$([ -n "$RECORD_DECISION_INPUT" ] && echo exclude || echo include)" || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) if [ "$CONTRACT_CHANGE_REASON" = CONTRACT_CHANGE_BLOCKED ]; then
       contract_change_next="차단 사유를 해소한 뒤 다시 계획한다. 후보(초안·ledger 뒤 새 결정 줄)를 거두려면 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --contract-change-hold 로 보관한다(파일을 손으로 옮기거나 원장 줄을 지우지 않는다)"
     else
       contract_change_next="위 계획을 사용자에게 보이고 승인을 받으면 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --contract-change-apply $(jq -r '.plan_id' "$CONTRACT_CHANGE_PLAN") 로 적용한다(적용 직전 같은 계산을 다시 해 ID 가 다르면 적용하지 않는다). 거절하면 초안을 고치거나 거둔다"
     fi
     # 이 멈춤이 승인을 기다리는 계획을 run-state 의 멈춤 항목에 함께 싣는다(write_state) — 관찰자가 applied.jsonl 의 같은 계획 ID·후보 정본 sha 로만 해결을 판정한다.
     #   run-state 를 쓰지 않는 실행(--record-decision 등)은 싣지도 않는다. 계획을 읽지 못하면 싣지 않을 뿐 멈춤은 같다
     WAIT_PLAN_ID="$(jq -r '.plan_id // empty' "$CONTRACT_CHANGE_PLAN" 2>/dev/null || true)"
     WAIT_PLAN_CANDIDATE="$(jq -r '.binding.candidate_canonical_sha256 // empty' "$CONTRACT_CHANGE_PLAN" 2>/dev/null || true)"
     stop_need_user "$CONTRACT_CHANGE_REASON" "$CONTRACT_CHANGE_DETAIL. $contract_change_next";;
  *) env_error "계약 변경 계획 계산 실패: $CONTRACT_CHANGE_DETAIL";;
esac
contract_rc=0; contract_journal_sync || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) stop_need_user DECISION_JOURNAL_TAMPERED "사용자 결정 원장($ROOT/$DECISIONS_JOURNAL)의 기록된 앞부분이 바뀌었다(append-only): $CONTRACT_GATE_DETAIL — 바뀐 줄을 되돌린 뒤 재실행한다. 자동 복구 없음";;
  2) stop_need_docs DECISION_JOURNAL_INVALID "사용자 결정 원장($ROOT/$DECISIONS_JOURNAL)의 새 줄을 받을 수 없다(USER_DECISION 스키마·id·link·gap 답 scope·플레이스홀더): $CONTRACT_GATE_DETAIL — 오케스트레이터가 자기 새 줄을 고친 뒤 재실행";;
  *) env_error "사용자 결정 원장 검증 실패($DECISIONS_JOURNAL)";;
esac
if [ -n "$RECORD_DECISION_INPUT" ]; then
  if [ -n "$CHAIN_RECOVERY_PLAN" ] &&
      ! { [ -n "$CHAIN_RECOVERY_GAP_VALIDATED" ] && jq -e '.event.kind == "DOC_GAP"' "$RECORD_DECISION_INPUT" >/dev/null; }; then
    chain_recovery_stop_verdict "" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 중에는 현재 확인된 DOC_GAP에 대한 답만 기록할 수 있습니다."
  fi
  contract_rc=0; decision_record_run "$RECORD_DECISION_INPUT" || contract_rc=$?
  case "$contract_rc" in
    0) log "$DECISION_RECORD_STATUS: $DECISION_RECORD_DETAIL"; feature_result_block 0 "$DECISION_RECORD_STATUS" "" "$DECISION_RECORD_DETAIL"; exit 0;;
    2) stop_need_docs DECISION_INPUT_INVALID "사용자 답 입력($RECORD_DECISION_INPUT)을 기록하지 않았다(원장·체크포인트·run-state 불변, 모델 호출 0회): $DECISION_RECORD_DETAIL — 입력을 고친 뒤 같은 명령을 다시 실행한다";;
    *) env_error "사용자 답 기록 실패: $DECISION_RECORD_DETAIL";;
  esac
fi
if [ -f "$CONTRACT_DRAFT" ]; then
  contract_feature_id_required
  contract_design_accepted=0; consensus_stage_accepted design && contract_design_accepted=1
  contract_rc=0; contract_draft_accept "$CONTRACT_FEATURE_ID" "$contract_design_accepted" || contract_rc=$?
  case "$contract_rc" in
    0) log "계약 초안 수용 — 정본 $ROOT/$CONTRACT_FILE (sha $(contract_file_sha "$CONTRACT_FILE" | cut -c1-12), stage $(contract_stage))${CONTRACT_GATE_DETAIL:+, 하위 절 STALE 진단(impl 게이트가 막는다): $CONTRACT_GATE_DETAIL}";;
    1) stop_need_docs CONTRACT_DRAFT_INVALID "계약 초안($ROOT/$CONTRACT_DRAFT)을 수용하지 않았다(정본·state·원장 불변, 초안 그대로): $CONTRACT_GATE_DETAIL — 진단 전체: $ROOT/$CONTRACT_DRAFT_REJECTION. 초안을 고친 뒤 재실행";;
    3) stop_need_user CONTRACT_PREFLIGHT_ERROR "프로젝트 계약 preflight(CONTRACT_PREFLIGHT_CMD)를 끝까지 실행하지 못해 계약 초안($ROOT/$CONTRACT_DRAFT)을 수용하지 않았다(정본·state·원장 불변, 초안 그대로, 모델 호출 0회, 자동 원복 없음): $CONTRACT_GATE_DETAIL. 원인을 고친 뒤 재실행";;
    *) env_error "계약 초안 수용 중 오류($CONTRACT_DRAFT)";;
  esac
fi

# 실시간 로그 뷰어. 저장소별 lock을 먼저 선점해 러너 재실행·동시 실행이
# 같은 뷰어 터미널을 여러 개 열지 못하게 한다.
live_pid_active() { # pid-file
  local pid
  [ -f "$1" ] || return 1
  IFS= read -r pid < "$1"
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  kill -0 "$pid" 2>/dev/null
}
claim_live_launch_lock() {
  LIVE_LOCK_DIR="$WORK_DIR/.feature-live.lock"
  mkdir "$LIVE_LOCK_DIR" 2>/dev/null && return 0
  if live_pid_active "$LIVE_LOCK_DIR/viewer.pid" \
     || live_pid_active "$LIVE_LOCK_DIR/launcher.pid"; then
    return 1
  fi

  # 강제 종료 등으로 남은 stale lock은 고유 경로로 옮긴 뒤 회수한다.
  local stale_lock="$LIVE_LOCK_DIR.stale.$$"
  if mv "$LIVE_LOCK_DIR" "$stale_lock" 2>/dev/null; then
    rm -rf "$stale_lock"
  fi
  mkdir "$LIVE_LOCK_DIR" 2>/dev/null
}

# 공용 배치의 뷰어는 이 버전의 것이고 볼 트리를 인자로 받는다. 프로젝트 사본은 실행 루트의 파일이다
if [ "$FEATURE_LAYOUT" = shared ]; then live_viewer="$SKILL_DIR/scripts/feature-live"; live_args=(--root "$ROOT" --lock-held); live_command="'$live_viewer' --root '$ROOT' --lock-held"
else live_viewer="$ROOT/feature-live"; live_args=(--lock-held); live_command="$live_viewer --lock-held"; fi
if [ -x "$live_viewer" ] && claim_live_launch_lock; then
  printf '%s\n' "$$" > "$LIVE_LOCK_DIR/launcher.pid"
  live_launched=0
  case "$(uname)" in
    Darwin)
      # Terminal 이 응답하지 않으면(자동화 권한 대기·잠긴 화면) AppleEvent 는 120초를 기다린다. 뷰어는 편의 기능이라 러너를 세우지 않는다
      osascript -e "tell application \"Terminal\" to do script \"$live_command\"" >/dev/null 2>&1 </dev/null & live_osa=$!
      live_wait=0
      while kill -0 "$live_osa" 2>/dev/null && [ "$live_wait" -lt 50 ]; do sleep 0.1; live_wait=$((live_wait + 1)); done
      if kill -0 "$live_osa" 2>/dev/null; then
        kill "$live_osa" 2>/dev/null || true; wait "$live_osa" 2>/dev/null || true
        log "[WARN] Terminal 이 5초 안에 응답하지 않아 라이브 뷰어를 띄우지 않았다 — 직접 보려면: $live_command"
      elif wait "$live_osa"; then live_launched=1; fi
      ;;
    Linux)
      (x-terminal-emulator -e "$live_viewer" "${live_args[@]}" \
        || gnome-terminal -- "$live_viewer" "${live_args[@]}") >/dev/null 2>&1 &
      live_launched=1
      ;;
  esac
  if [ "$live_launched" = 0 ]; then
    rm -f "$LIVE_LOCK_DIR/launcher.pid"
    rmdir "$LIVE_LOCK_DIR" 2>/dev/null || true
  fi
fi

# ---------- DONE 이후 승인 지문 확인과 재승인 (--reapprove) — 모델·검사 명령 0회 ----------
# 옵션 없는 DONE 재실행의 경고. verify_approved_fingerprint 는 성공 시 stdout 에 한 줄을 써서 지문이 유효한 재실행의 출력을 바꾸므로 직접 비교한다.
done_approval_fingerprint_warn() {
  local current
  if [ ! -f "$WORK_DIR/approved.fingerprint" ] || ! current="$(compute_approval_fingerprint 2>/dev/null)"; then
    log "[WARN] 승인 지문을 확인할 수 없다(approved.fingerprint 없음 또는 현재 지문 계산 실패) — --finalize 전에 범위 manifest·승인 기록을 확인"
    return 0
  fi
  [ "$(cat "$WORK_DIR/approved.fingerprint")" != "$current" ] || return 0
  if [ -n "$FEATURE_ID" ]; then
    log "[WARN] 승인 지문이 현재 worktree 와 달라 --finalize 가 거부된다 — 재리뷰·verify(유료 리뷰어 호출)는 사용자 승인 뒤 feature-run.sh --feature $FEATURE_ID --reapprove 로 한다"
  else
    log "[WARN] 승인 지문이 현재 worktree 와 달라 --finalize 가 거부된다 — 재승인은 --feature 모드에서만 할 수 있다"
  fi
}
# 거부는 run-state·usage-summary 를 바꾸지 않는다 — review RUNNING 전이 전까지는 STATE_WRITES_FROZEN 이 켜져 있어 EXIT trap 의 on_unexpected_exit 도 쓰지 못한다.
reapprove_reject() { # 사유 다음-행동
  echo "[FAIL] 재승인 거부 — $1. $2" >&2
  skill_reference_hint DONE REAPPROVE_REJECTED
  feature_result_block 1 DONE REAPPROVE_REJECTED "$1. $2"
  exit 1
}
reapprove_not_done_warn() { # status
  log "[WARN] --reapprove: run-state 가 DONE 이 아니다(status $1) — 효과 없음, 일반 재개 규칙대로 진행"
}
# 사전 판정(finalize 기록 → 승인 지문 → 범위 밖 경고 → 지문 유효 종료 → 합의·구현 입력) → 재승인 기록 → review RUNNING 전이.
# 거부·지문 유효면 여기서 끝난다. 돌아오면 호출자가 stage 힌트를 review 로 바꾼다.
reapprove_start() {
  local src_root created rec rec_status prev_fp cur_fp cur_tree approved_tree="" approved_review="" baseline="" out_of_scope="" path failed="" scratch
  local changed="" patch_rel="" patch stamp dup ps pathspecs=()
  src_root="$(jq -r '.source_root // empty' "$WORK_DIR/feature.json")"
  created="$(jq -r '.created_at // empty' "$WORK_DIR/feature.json")"
  for rec in "$(feature_finalize_archive_dir "$src_root" "$FEATURE_ID")"/*/finalize.json; do
    [ -f "$rec" ] || continue
    [ -n "$created" ] && [ "$(jq -r '.bootstrap_created_at // empty' "$rec")" = "$created" ] || continue
    rec_status="$(jq -r '.status // empty' "$rec")"
    case "$rec_status" in
      APPLIED|APPLIED_CLEANUP_INCOMPLETE|FINALIZED)
        reapprove_reject "이 worktree 의 결과가 이미 원본에 반영됐다(finalize 기록 $rec, status $rec_status)" "반영된 피처는 재승인하지 않는다 — 원본에서 변경을 확인한다";;
    esac
  done
  [ -f "$WORK_DIR/approved.fingerprint" ] \
    || reapprove_reject "이전 승인 지문이 없다($WORK_DIR/approved.fingerprint)" "재승인은 승인된 DONE 피처에만 쓴다 — 승인 기록을 확인한다"
  prev_fp="$(cat "$WORK_DIR/approved.fingerprint")"
  cur_fp="$(compute_approval_fingerprint)" \
    || reapprove_reject "현재 승인 지문 계산 실패" "범위 manifest(feature-scope.json·feature-scope.lock.json)를 확인한다"
  cur_tree="$(snapshot_worktree_tree)" || reapprove_reject "작업 트리 스냅샷 실패" "git 상태를 확인한 뒤 다시 실행한다"
  if jq -e '.next_step=="APPROVE"' "$WORK_DIR/review-impl.json" >/dev/null 2>&1; then
    approved_tree="$(jq -r '.tree // empty' "$WORK_DIR/review-impl.json")"
    approved_review="$(jq -r '.review // empty' "$WORK_DIR/review-impl.json")"
    git cat-file -e "$approved_tree^{tree}" 2>/dev/null || approved_tree=""
  fi
  if [ -n "$approved_tree" ]; then
    [ ! -f "$WORK_DIR/worker-baseline.tree" ] || baseline="$(cat "$WORK_DIR/worker-baseline.tree")"
    out_of_scope="$(feature_scope_violations "$approved_tree" "$cur_tree" "$baseline")"
    while IFS= read -r path; do
      [ -z "$path" ] || log "[WARN] 범위 밖 변경 — $path (리뷰·승인 지문 대상이 아니며 finalize 때 원본에 함께 반영된다)"
    done <<< "$out_of_scope"
  else
    log "[WARN] 승인 당시 tree 를 알 수 없어 범위 밖 변경 목록을 만들지 못했다(review-impl.json 의 APPROVE tree 없음)"
  fi
  if [ "$prev_fp" = "$cur_fp" ]; then
    echo "[reapprove] 승인 지문 유효 — 재승인할 범위 안 변경이 없다(모델 호출 0회)"
    skill_reference_hint DONE ""
    feature_result_block 0 DONE "" "승인 지문 유효 — 재승인할 범위 안 변경이 없다"
    exit 0
  fi
  # 판정 함수 가운데 all_units_done(.unit-contract 재렌더링)·두 가드(통과 시 비활성화)는 파일을 쓴다 — 거부 전에는 아무것도 쓰이지 않게 사본 위에서만 판정한다.
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/feature-reapprove-XXXXXX")" || env_error "재승인 판정용 임시 디렉터리 생성 실패"
  failed="$(
    [ ! -f "$BASELINE_GUARD" ] || cp "$BASELINE_GUARD" "$scratch/baseline.guard.json"
    [ ! -f "$WORKER_OUTCOME_GUARD" ] || cp "$WORKER_OUTCOME_GUARD" "$scratch/worker-outcome.guard.json"
    BASELINE_GUARD="$scratch/baseline.guard.json"; WORKER_OUTCOME_GUARD="$scratch/worker-outcome.guard.json"
    unit_contract_current() { # unit.sh 의 같은 이름 함수와 같은 계산 — closure 위치만 임시 디렉터리
      UC_DIR="$scratch/unit-contract/$1"; UC_LOCAL=""; UC_GLOBAL=""
      unit_contract_render "$1" "$UC_DIR" || return 1
      UC_LOCAL="$(sha256_stdin < "$UC_DIR/local.json")"; UC_GLOBAL="$(sha256_stdin < "$UC_DIR/global.json")"
    }
    consensus_stage_accepted design || printf ' %s' "consensus_stage_accepted(design)"
    ! doc_gap_pending || printf ' %s' doc_gap_pending
    impl_docs_accepted || printf ' %s' impl_docs_accepted
    jq -e '.status=="DONE"' "$WORKER_RESULT" >/dev/null 2>&1 || printf ' %s' "worker-result.status==DONE"
    [ ! -f "$UNITS_MANIFEST_LOCK" ] || all_units_done || printf ' %s' all_units_done
    require_baseline_guard_resolved || printf ' %s' require_baseline_guard_resolved
    require_worker_outcome_guard_resolved || printf ' %s' require_worker_outcome_guard_resolved
  )"
  rm -rf "$scratch"
  [ -z "$failed" ] || reapprove_reject "합의·구현 입력이 DONE 당시와 다르다(거짓인 판정:$failed)" \
    "재승인은 범위 안 코드 변경만 다룬다 — 합의 문서·unit 계약을 DONE 당시로 되돌리거나 사용자가 처리 방법을 정한다"
  # 기록 → run-state 전이 순서: 전이 뒤 기록 없이 중단되면 재개된 실행이 재승인의 증거를 남기지 못한다.
  # 기록·전이가 끝날 때까지 동결을 유지한다 — 그 사이 실패가 DONE 을 ENV_ERROR 로 덮으면 다음 옵션 없는 재실행이 design 부터 다시 돈다.
  if [ -n "$approved_tree" ]; then
    while IFS= read -r ps; do pathspecs+=(":(literal)$ps"); done < <(feature_scope_pathspecs)
    changed="$(git diff --no-renames --name-only "$approved_tree" "$cur_tree" -- "${pathspecs[@]}")" || env_error "재승인 기록: 범위 안 변경 목록 계산 실패"
    stamp="$(date '+%Y%m%d-%H%M%S')"; dup=1
    patch="$WORK_DIR/reviews/reapprove-$stamp.patch"
    while [ -e "$patch" ]; do dup=$((dup + 1)); patch="$WORK_DIR/reviews/reapprove-$stamp-$dup.patch"; done
    git diff --binary "$approved_tree" "$cur_tree" -- "${pathspecs[@]}" > "$patch" || env_error "재승인 기록: patch 저장 실패 ($patch)"
    patch_rel="${patch#"$WORK_DIR"/}"
  fi
  jq -nc --arg started "$(date '+%FT%T%z')" --arg prev "$prev_fp" --arg cur "$cur_fp" --arg review "$approved_review" \
    --arg approved_tree "$approved_tree" --arg cur_tree "$cur_tree" --arg changed "$changed" --arg oos "$out_of_scope" --arg patch "$patch_rel" \
    'def lines: split("\n") | map(select(length > 0));
     {version:1, started_at:$started, previous_fingerprint:$prev, current_fingerprint:$cur,
      approved_review:(if $review=="" then null else $review end), approved_tree:(if $approved_tree=="" then null else $approved_tree end),
      current_tree:$cur_tree, changed_in_scope:($changed | lines), out_of_scope_changes:($oos | lines),
      since_approval_patch:(if $patch=="" then null else $patch end)}' >> "$WORK_DIR/reapprovals.jsonl" \
    || env_error "재승인 기록 저장 실패: $WORK_DIR/reapprovals.jsonl"
  STATE_WRITES_FROZEN=0
  write_state review RUNNING "" "reapprove: DONE 이후 범위 안 변경 재승인(사용자 명령 --reapprove) — 이전 승인 지문 ${prev_fp:0:12}" \
    || { STATE_WRITES_FROZEN=1; env_error "재승인 상태 전이(review RUNNING) 실패: $STATE"; }
  log "재승인 시작 — 기록 $WORK_DIR/reapprovals.jsonl${patch_rel:+, 승인 이후 범위 안 patch $WORK_DIR/$patch_rel} → review(새 attempt Round 1)부터"
}

# ---------- 재개 지점 결정: state 힌트 + 산출물 교차 확인 ----------
TEST_RETRIES=0; STALE_COUNT=0; FAST_CHECK_RETRIES=0; STAGE=design; RUN_STATE_LOADED=1
if [ -f "$STATE" ]; then
  TEST_RETRIES="$(jq -r '.test_retries // 0' "$STATE")"
  FAST_CHECK_RETRIES="$(jq -r '.fast_check_retries // 0' "$STATE")"   # 필드 없는 옛 run-state = 0
  STALE_COUNT="$(jq -r '.stale_count // 0' "$STATE")"
  hinted="$(jq -r '.stage' "$STATE")"
  hinted_status="$(jq -r '.status' "$STATE")"
  # 이미 DONE: 워커·리뷰어·테스트·검사 명령을 다시 부르지 않는다. 사후 분석 보고서가 없을 때만(이 기능 이전의 DONE, 생성 실패) 기존 기록에서 다시 만든다(모델 호출 0회).
  # 승인 지문이 현재 worktree 와 다르면 경고만 한다(run-state·종료 코드 불변). --reapprove 는 사전 판정·기록 뒤 stage 힌트를 review 로 바꾼다 —
  # done 힌트를 따르면 done stage 가 리뷰 없이 DONE 을 다시 기록한다.
  if [ "$hinted_status" = DONE ]; then
    [ -z "$REVIEW_RESOLUTION_INPUT" ] || { echo "[FAIL] --review-resolution: 이 피처는 이미 DONE 이다 — 대기 중인 리뷰 결정이 없다(아무것도 바꾸지 않았다)" >&2; exit 1; }
    if [ "$REAPPROVE" = 0 ]; then
      log "이미 DONE 상태. --new 로 새 피처를 시작하라."; done_approval_fingerprint_warn; report_terminal_usage; skill_reference_hint DONE ""; feature_result_block 0 DONE "" "이미 DONE"; exit 0
    fi
    reapprove_start; hinted=review
  elif [ "$hinted_status" = USER_ACCEPTED_UNAPPROVED ]; then
    # 사용자 수용으로 끝난 피처: 리뷰·수정·검사·모델을 다시 부르지 않는다. 리뷰 결정·재승인·새 리뷰 시도로 잇지 않는다(상태 불변).
    if [ -n "$REVIEW_RESOLUTION_INPUT" ] || [ "$REAPPROVE" = 1 ] || [ "$NEW_REVIEW_ATTEMPT" = 1 ]; then
      echo "[FAIL] 이 피처는 사용자 수용(USER_ACCEPTED_UNAPPROVED — 리뷰 미승인)으로 끝났다 — 리뷰 결정·재승인·새 리뷰 시도로 잇지 않는다(아무것도 바꾸지 않았다). 원본 반영은 --apply-unapproved --plan 으로 계획부터, 처음부터 다시 하려면 --new" >&2
      exit 1
    fi
    if ua_why="$(user_acceptance_current)"; then
      log "사용자 수용으로 끝난 피처(DONE 아님) — $(user_acceptance_summary). 모델·검사 재실행 없음. 원본 반영: feature-run.sh --feature ${FEATURE_ID:-<id>} --apply-unapproved --plan"
    else
      log "[WARN] 사용자 수용 기록이 지금 상태와 맞지 않는다: $ua_why — 이 상태로는 --apply-unapproved 가 거부된다. run-state 는 그대로(모델 0회)"
    fi
    report_terminal_usage
    skill_reference_hint USER_ACCEPTED_UNAPPROVED ""; feature_result_block 0 USER_ACCEPTED_UNAPPROVED "" ""; exit 0
  elif [ "$REAPPROVE" = 1 ]; then
    reapprove_not_done_warn "$hinted_status"
  fi
  # doc-gap 힌트인데 체크포인트가 더 이상 pending 이 아니면(RESOLVED 직후 죽음) worker 부터 — 완료 unit 은 건너뛰고 review 로 간다
  case "$hinted" in preflight|"") STAGE=design;; doc-gap) STAGE=worker;; *) STAGE="$hinted";; esac
elif [ "$REAPPROVE" = 1 ]; then
  reapprove_not_done_warn 없음
fi
# 활성 기준선 가드는 stage 와 관계없이 파이프라인 전체를 막는다 — 특히 verify 단계의 worker-fix 가 기준선을 바꿔 멈춘 뒤
# verify 로 재진입하는 경로: exact files 범위에서는 범위 밖 변경·기준선 변경이 승인 지문에 안 잡혀 리뷰 루프·run_worker 를 거치지 않고
# 테스트만 통과하면 DONE 이 된다. run_worker 안의 검사는 이 전역 검사 뒤 다른 세션이 기준선을 바꾸는 경우를 호출 직전에 다시 막는다.
require_baseline_guard_resolved \
  || stop_need_user SCOPE_BASELINE_CHANGED "worker-baseline.tree 가 직전 중단 시점의 기대값($(jq -r .expected "$BASELINE_GUARD"))으로 복구되지 않음 — 되돌린 뒤 재실행. 자동 복구 없음 (stage $STAGE 재개 전 전역 검사)"
# 직전 워커 호출의 완료 여부가 불확실(결과 JSON 없음/깨짐 + 작업 트리 변경 + rc≠0)한 채 멈췄으면, 사용자가 작업 트리를 호출 전 tree 로
# 되돌리기 전에는 stage 와 무관하게 모델·테스트 호출 0회로 다시 멈춘다 — 같은 편집을 정상 반영된 작업 위에 반복하지 않는다.
worker_outcome_rc=0; require_worker_outcome_guard_resolved || worker_outcome_rc=$?
[ "$worker_outcome_rc" = 0 ] || [ -z "$CHAIN_RECOVERY_PLAN" ] || chain_recovery_stop_verdict "" 1 WORKER_OUTCOME_UNCERTAIN "$WORKER_OUTCOME_GUARD"
[ "$worker_outcome_rc" = 0 ] \
  || stop_need_user WORKER_OUTCOME_UNCERTAIN "직전 워커 호출($(jq -r '.label' "$WORKER_OUTCOME_GUARD"))이 작업 트리를 바꿨지만 유효한 결과 JSON 없이 exit $(jq -r '.raw_exit_code' "$WORKER_OUTCOME_GUARD") 로 끝났고, 작업 트리가 호출 전 tree($(jq -r '.expected' "$WORKER_OUTCOME_GUARD"))로 복구되지 않음 — 변경 내용을 확인한 뒤 ① 호출 전 tree 로 명시적으로 되돌리고 재실행(워커 재호출) 하거나 ② 변경을 유지하려면 사용자가 직접 정리. 자동 원복·자동 재호출 없음 (stage $STAGE 재개 전 전역 검사)"
# ---------- 사용자 수용(ACCEPT_CURRENT) 뒤 최종 검사 — 모델 호출 0회, 수정 턴 없음 ----------
# 정상 verify 와 같은 명령·한도(RISK_VERIFY_CMD → TEST_CMD+LINT_CMD, VERIFY_TIMEOUT_SEC)로 에스컬레이션 당시 코드를 검사한다. 위반·실패·시간 초과·불명 종료는
# 워커·수정자·리뷰어를 부르지 않고 멈춘다(재실행하면 검사부터 다시). 통과하면 tree 에 묶인 user-acceptance.json 을 쓰고 USER_ACCEPTED_UNAPPROVED(DONE 아님)로 끝낸다.
# unit 정적 검사·targeted test 는 다시 돌리지 않는다(기록에 NOT_RERUN 으로 남긴다). approved.fingerprint·리뷰 체크포인트는 쓰지 않는다.
user_acceptance_run() {
  local drift tree_before tree_after rv_rc risk ua_log ua_limit ua_detail ua_status ua_digest="" ua_owned=false ua_attr ua_lines line
  drift="$(review_escalation_drift | paste -sd, -)"
  [ -z "$drift" ] || stop_need_user USER_ACCEPTANCE_STALE "사용자가 에스컬레이션 $(review_escalation_field '.escalation_id') 에 ACCEPT_CURRENT 로 답한 뒤 전제가 바뀌었다: $drift — 수용한 코드·계약이 아니다. 바뀐 것을 되돌리고 재실행하거나, 처음부터 다시 하려면 --new. 수용을 다른 코드로 옮기지 않는다(모델 0회)"
  tree_before="$(snapshot_worktree_tree)" || env_error "사용자 수용 검사 전 작업 트리 스냅샷 실패"
  STAGE=verify
  write_state verify RUNNING "" "사용자 수용(ACCEPT_CURRENT) 최종 검사 — 모델 0회, 수정 턴 없음"
  rv_rc=0; risk_verify_run "user-acceptance ($(review_escalation_field '.escalation_id'))" || rv_rc=$?
  case "$rv_rc" in
    0) risk=PASS;;
    10) risk=SKIPPED;;
    20|30|40) stop_need_user USER_ACCEPTANCE_VERIFY_FAILED "사용자 수용 뒤 위험도별 추가 검증(${RISK_VERIFY_CMD:-})이 통과하지 않았다(rc $rv_rc, $CHECK_KIND: $CHECK_DETAIL) — 수용 경로는 수정 턴을 만들지 않는다(워커·수정자·리뷰어 0회). TEST_CMD 는 실행하지 않았다. 로그: $CHECK_LOG, 기록: $CHECK_RECORD. 원인을 해소하고 재실행하면 검사부터 다시 돈다. 코드를 고치면 수용한 코드가 아니게 된다(USER_ACCEPTANCE_STALE)";;
    *) env_error "위험도별 추가 검증 헬퍼 실패(rc $rv_rc) — 검사 결과를 알 수 없으므로 수용을 확정하지 않는다";;
  esac
  ua_log="$WORK_DIR/reviews/acceptance-verify-$(date '+%Y%m%d-%H%M%S').log"; [ ! -e "$ua_log" ] || ua_log="${ua_log%.log}-$$.log"
  ua_limit="${VERIFY_TIMEOUT_SEC:-3600}"
  ua_status="${ua_log%.log}.status"
  : > "$ua_status" || env_error "사용자 수용 검사 명령별 종료 코드 기록 파일 생성 실패: $ua_status"
  baseline_notice_write || env_error "기준선 고지($BASELINE_NOTICE) 기록 실패"
  log "$(baseline_notice_line)"
  if jq -e '.applicable' "$BASELINE_NOTICE" >/dev/null; then
    mkdir -p "$WORK_DIR/baseline-check" || env_error "기준선 작업 디렉터리 생성 실패"
    ua_digest="$(baseline_ignored_digest)" || ua_digest=""
  fi
  log "사용자 수용 최종 검사: $TEST_CMD → $LINT_CMD (합산 제한 ${ua_limit}s, 로그 $ua_log)"
  set +e
  bounded_group_run user-acceptance-verify "$ua_limit" 10 "${ua_log%.log}.timeout" "$ua_log" "$PWD" \
    env "${BASELINE_ENV_UNSET_ARGS[@]}" bash -c 'trap : TERM; echo "start test" >> "$3"; bash -o pipefail -c "$1"; rc=$?; echo "exit test $rc" >> "$3"; [ "$rc" = 0 ] || exit "$rc"
      echo "[$(date "+%F %T")] [feature-run] 린트: $2"; echo "start lint" >> "$3"; bash -o pipefail -c "$2"; rc=$?; echo "exit lint $rc" >> "$3"; exit "$rc"' verify "$TEST_CMD" "$LINT_CMD" "$ua_status"
  set -e
  test_outcome_classify
  tree_after="$(snapshot_worktree_tree)" || env_error "사용자 수용 검사 뒤 작업 트리 스냅샷 실패"
  ua_detail="로그 $ua_log, 결과 $TEST_OUTCOME(exit $BOUNDED_EXIT_CODE${TEST_OUTCOME_CAUSE:+, 원인 $TEST_OUTCOME_CAUSE}), 한도 ${ua_limit}s"
  [ "$tree_after" = "$tree_before" ] || stop_need_user USER_ACCEPTANCE_VERIFY_FAILED "사용자 수용 최종 검사가 작업 트리를 바꿨다(${tree_before:0:12} → ${tree_after:0:12}) — 검사한 코드와 수용한 코드가 같다고 할 수 없다. 변경은 되돌리지 않았다. 원인(자동 포맷·생성 파일)을 확인하고 정리한 뒤 재실행. $ua_detail"
  if [ "$TEST_OUTCOME" = FAIL ]; then
    ! baseline_role_trees_reach "$tree_before" || ua_owned=true
    ua_attr="$(baseline_attribution "$ua_status" "$ua_owned" "$ua_digest")" || env_error "사용자 수용 검사 실패의 기준선 귀속 계산 실패"
    ua_lines="$(jq -r '.[].line' <<< "$ua_attr")"
    while IFS= read -r line; do log "$line"; done <<< "$ua_lines"
    ua_detail="$ua_detail. 명령별 귀속(진단 — 결과를 바꾸지 않는다): $(paste -sd' ' - <<< "$ua_lines")"
  fi
  [ "$TEST_OUTCOME" = PASS ] || stop_need_user USER_ACCEPTANCE_VERIFY_FAILED "사용자 수용 뒤 최종 검사(TEST_CMD+LINT_CMD)가 통과하지 않았다 — $ua_detail. 수용 경로는 수정 턴을 만들지 않는다(워커·수정자·리뷰어 0회). 환경 원인이면 해소하고 재실행(검사부터 다시). 코드를 고쳐야 하면 수용 대신 FIX 경로가 필요하다 — 이 피처를 처음부터 다시 하거나(--new) 사용자에게 결정을 받는다"
  jq -n --argjson v "$USER_ACCEPTANCE_VERSION" --slurpfile e "$REVIEW_ESCALATION" --arg tree "$tree_after" --arg risk "$risk" \
     --arg tl "$TEST_OUTCOME" --argjson rc "$BOUNDED_EXIT_CODE" --arg log "$ua_log" --arg test_cmd "$TEST_CMD" --arg lint_cmd "$LINT_CMD" --arg now "$(date '+%FT%T%z')" \
    '$e[0] as $e | {version:$v, feature_id:$e.feature_id, escalation_id:$e.escalation_id, reason:$e.reason, attempt:$e.attempt, round:$e.round,
      review:$e.review, review_sha256:$e.review_sha256, resolution_sha256:$e.resolution.resolution_sha256, resolution_seq:$e.resolution.seq,
      review_status:"NOT_APPROVED", user_acceptance:"ACCEPT_CURRENT", unresolved_issues:$e.issues, tree:$tree, snapshot:$e.snapshot,
      verification:{status:"PASS", risk_verify:$risk, test_lint:{status:$tl, exit_code:$rc, log:$log, test_cmd:$test_cmd, lint_cmd:$lint_cmd},
        unit_checks:"NOT_RERUN", targeted_tests:"NOT_RERUN"},
      apply_status:"NOT_APPLIED", recorded_at:$now}' > "$USER_ACCEPTANCE.tmp" && mv "$USER_ACCEPTANCE.tmp" "$USER_ACCEPTANCE" \
    || env_error "사용자 수용 기록($USER_ACCEPTANCE) 저장 실패 — 수용을 확정하지 않는다"
  STAGE=done
  write_state done USER_ACCEPTED_UNAPPROVED "" "$(user_acceptance_summary). DONE 아님 — 리뷰 승인 없이 사용자가 지금 코드를 수용했다. 원본 반영은 사용자 지시 뒤 feature-run.sh --feature ${FEATURE_ID:-<id>} --apply-unapproved --plan 부터. 커밋은 사용자 지시 시에만"
  log "USER_ACCEPTED_UNAPPROVED — $(user_acceptance_summary)"
  report_terminal_usage
  skill_reference_hint USER_ACCEPTED_UNAPPROVED ""
  feature_result_block 0 USER_ACCEPTED_UNAPPROVED "" "$ua_detail"
  exit 0
}
# ---------- 구현 리뷰 사용자 결정 (scripts/lib/state/review-resolution.sh) — 합의·unit 계약 판정보다 먼저, 모델 호출 0회 ----------
# 리뷰 결정은 계약 결정이 아니다. 대기 중에 계약 입력이 바뀌었으면 아래의 합의·영향 확정 판정이 아니라 이 게이트가 먼저 이유와 선택지를 알린다.
require_review_resolution_guard_resolved \
  || stop_need_user REVIEW_RESOLUTION_TAMPERED "편집 역할($(jq -r '.actor' "$REVIEW_RESOLUTION_GUARD")) 호출 중 리뷰 결정 기록($REVIEW_ESCALATION · $REVIEW_RESOLUTIONS · reviews/impl-attempt-*/review-resolution-*.json)이 바뀌었다 — 편집 역할은 사용자 결정 기록을 쓸 수 없다. 그 파일들을 호출 전 상태로 되돌린 뒤 재실행(되돌리기 전에는 모델 0회로 같은 사유). 자동 복구 없음"
[ "$(review_escalation_step)" != CORRUPT ] || stop_need_user REVIEW_ESCALATION_CORRUPT "$(review_escalation_corrupt_detail)"
if [ -n "$REVIEW_RESOLUTION_INPUT" ]; then
  review_resolution_accept "$REVIEW_RESOLUTION_INPUT" \
    || stop_need_user REVIEW_RESOLUTION_INVALID "리뷰 결정 입력($REVIEW_RESOLUTION_INPUT)을 수용하지 않았다: $(printf '%s' "$REVIEW_RESOLUTION_ERRORS" | paste -sd';' -). 대기 기록·원장·체크포인트는 그대로다(모델 0회). 입력을 고쳐 다시 넘긴다.$( [ ! -f "$REVIEW_ESCALATION" ] || printf ' 현재 상태: %s' "$(review_escalation_step)")"
  case "$REVIEW_RESOLUTION_OUTCOME" in
    STOP) stop_need_user REVIEW_ESCALATION "사용자가 STOP(보류)으로 답했다 — 아무것도 기록하지 않았고 대기 상태 그대로다(모델 0회). $(review_escalation_detail)";;
    DUPLICATE) log "리뷰 결정 입력은 이미 수용한 같은 답이다($(review_escalation_field '.escalation_id'), 상태 $(review_escalation_step)) — 다시 소비하지 않고 현재 상태에서 이어 간다";;
    *) log "리뷰 결정 수용: $(review_escalation_field '.escalation_id') → $REVIEW_RESOLUTION_OUTCOME (원장 $REVIEW_RESOLUTIONS #$(review_escalation_field '.resolution.seq'))$( [ "$REVIEW_RESOLUTION_OUTCOME" != ACCEPT_CURRENT ] || printf ' — 리뷰 승인 없는 사용자 수용: 모델 없이 최종 검사만 돌린다')";;
  esac
fi
# 수용(ACCEPTED)이 아직 확정되지 않았으면(검사 실패·수용 뒤 변경으로 멈춤) 명시적 새 리뷰 시도로 그 수용을 닫을 수 있다 — 확정된 수용은 위의 종료 상태 분기가 거부한다.
if [ "$NEW_REVIEW_ATTEMPT" = 1 ] && { review_escalation_open || { [ "$(review_escalation_step)" = ACCEPTED ] && [ ! -f "$USER_ACCEPTANCE" ]; }; }; then
  log "명시적 새 리뷰 시도(--new-review-attempt) — 리뷰 결정 대기($(review_escalation_field '.escalation_id'), $(review_escalation_step))를 SUPERSEDED 로 닫고 새 attempt Round 1 부터 리뷰"
  review_escalation_supersede "explicit new review attempt (--new-review-attempt)" || env_error "review-escalation-resume.json 갱신 실패"
fi
case "$(review_escalation_step)" in
  WAITING_USER) stop_need_user REVIEW_ESCALATION "$(review_escalation_detail)";;
  ACCEPTED) user_acceptance_run;;
  CONTRACT_CHANGE_PENDING)
    [ -n "$(review_escalation_drift contract)" ] \
      || stop_need_user REVIEW_CONTRACT_CHANGE_PENDING "사용자가 리뷰 에스컬레이션 $(review_escalation_field '.escalation_id') 에 CONTRACT_CHANGE 로 답했지만 계약 입력(정본·사용자 결정·conventions)이 그대로다 — 기존 계약 변경 절차(사용자 결정을 원장에 scope design|impl USER_DECISION 으로 붙이고 그 결정을 반영한 계약 초안(--contract-draft)을 수용)로 바꾼 뒤 재실행하면 기존 재합의·영향 확정 경로로 간다. 먼저 --contract-impact 로 영향 범위를 볼 수 있다. 결정 없이 새 리뷰를 원하면 --new-review-attempt. 모델 0회"
    log "CONTRACT_CHANGE 뒤 계약 입력이 바뀌었다($(review_escalation_drift contract | paste -sd, -)) — 리뷰 결정 대기를 닫고 기존 재합의·영향 확정 경로로 간다"
    review_escalation_supersede "contract changed after CONTRACT_CHANGE" || env_error "review-escalation-resume.json 갱신 실패";;
  RESOLVED)
    rr_drift="$(review_escalation_drift | paste -sd, -)"
    [ -z "$rr_drift" ] || stop_need_user REVIEW_RESOLUTION_STALE "수용한 리뷰 결정($(review_escalation_field '.escalation_id'), $(review_escalation_field '.resolution.outcome'))을 새 리뷰 attempt 에 잇기 전에 전제가 바뀌었다: $rr_drift — 과거 리뷰 결정은 다른 소스·계약에 적용하지 않는다. 바뀐 것을 되돌리고 재실행하거나, 결정 없이 처음부터 새 리뷰를 원하면 --new-review-attempt(계약이 바뀌었으면 기존 재합의가 먼저다). 모델 0회";;
esac
# unit 계약의 영향 확정이 필요한데 확정 파일이 없으면 합의 단계(검증자)로 가기 전에 모델 0회로 멈춘다. 구현 후 gap 대기 중에는 그 경로의 provenance 규칙이 먼저다.
doc_gap_pending || units_contract_preflight check
# 산출물이 힌트보다 뒤처져 있으면 뒤로 물린다 (state 만 믿지 않는다)
# 합의 PASS 판정은 scripts/lib/contract/consensus.sh 의 consensus_pass_current — 체크포인트(consensus-<target>.json)가 PASS 이고 계약 버전·
# 현재 입력 지문(request/design/impl docs + 그 target 범위의 [USER-QUESTION][scope=…])이 일치하며 가리키는 리뷰가 실제 PASS 여야 한다.
# scope=impl 결정은 impl 지문에만 들어가므로 impl 합의 뒤 추가된 사용자 결정은 design PASS 를 무효화하지 않는다.
# 파일명 정렬로 마지막 라운드 파일을 고르지 않는다 — 과거 round-02 PASS 가 새 round-01 BLOCK 을 가리고,
# 문서를 고친 뒤 재실행해도 합의 루프를 건너뛰는 경로가 있었다.
[ -f "$CONTRACT_FILE" ] || { STAGE=design; stop_need_docs DESIGN_MISSING "$ROOT/$CONTRACT_REQUEST_TXT(사용자 요구 원문)와 $ROOT/$CONTRACT_DRAFT(stage DESIGN — 템플릿 $SKILL_DIR/templates/feature-contract.toon 형식)를 작성한 뒤 다시 실행"; }
# design 단계 게이트(G2): request·design 관계를 검증자 호출 전에 검사한다(모델 0회). 하위 절(implementation·approach·units)은 보지 않는다.
contract_feature_id_required
contract_rc=0; contract_stage_gate DESIGN "$CONTRACT_FEATURE_ID" || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) STAGE=design; stop_need_docs CONTRACT_INVALID "계약 정본이 design 게이트(check --stage DESIGN)를 통과하지 못했다(검증자 호출 전, 모델 0회): $CONTRACT_GATE_DETAIL — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
  *) env_error "계약 design 게이트 검사 실패($CONTRACT_FILE)";;
esac
case "$STAGE" in
  impl|worker|review|verify|done)
    # design 진입 권한은 검증자 PASS 또는 design 에스컬레이션의 유효한 사용자 수리(USER_RESOLVED — PASS 아님, user-escalation-resume-design.json)다.
    # 사용자 수리 뒤 impl 로 넘어갔다가 재실행해도 design 검증자를 다시 부르지 않는다. 수리 뒤 입력이 또 바뀌었으면 둘 다 무효 → design 부터.
    consensus_stage_accepted design || { log "design 합의 PASS 가 현재 입력에 대해 유효하지 않음 — design 부터"; STAGE=design; };;
esac
# 구현 후 DOC_GAP 체크포인트가 pending 이면 impl 지문 추론보다 먼저 doc-gap 경로로 간다 — 사용자가 답을 원장에 붙이고 정본 DEC 에 반영하면
# impl PASS 지문은 당연히 stale 이 되지만 그것은 새 구현 제안이 아니라 pending gap 의 해결이다(검증자 재승인 없음). design PASS 는 위에서 이미 확인.
# 진입 전 단계(G1 초안 거부 등으로 힌트가 preflight → design)에서 멈췄던 재실행도 design PASS 가 유효하면 같은 우선순위다 — DOC_GAP 대기 중 초안 거부 뒤 impl 재합의로 빠지지 않는다.
if doc_gap_pending && { [ "$STAGE" != design ] || consensus_stage_accepted design; }; then
  log "DOC_GAP 재개 체크포인트 pending ($(doc_gap_next_step), origin $(doc_gap_field .origin)) — doc-gap 경로 우선"; STAGE=doc-gap
fi
case "$STAGE" in
  worker|review|verify|done)
    # impl PASS 가 stale 이어도 사용자가 해결한 gap 의 지문(doc-gap-resume.json)이 현재 입력과 같으면 impl 로 되돌리지 않는다(impl_docs_accepted).
    # impl 합의 에스컬레이션의 유효한 사용자 수리(user-escalation-resume-impl.json, USER_RESOLVED)도 워커 진입 권한이다 — impl 검증자를 다시 부르지 않는다.
    impl_docs_accepted || { log "impl 합의 PASS 가 현재 입력에 대해 유효하지 않음 — impl 부터"; STAGE=impl; };;
esac
case "$STAGE" in
  review|verify|done)
    { [ -f "$WORKER_RESULT" ] && jq -e '.status=="DONE"' "$WORKER_RESULT" >/dev/null 2>&1; } || STAGE=worker
    # 구현 단위 lock 이 있으면 모든 unit 의 done 체크포인트(내용 + 현재 spec 지문 + 현재 유효 계약 지문)도 유효해야 review 이상으로 간다 — worker-result.json 만 믿지 않는다.
    # 영향 확정 파일이 있으면 여기서 적용한다(이 경로는 worker stage 를 거치지 않을 수 있다).
    [ "$STAGE" = worker ] || units_contract_preflight apply
    if [ "$STAGE" != worker ] && [ -f "$UNITS_MANIFEST_LOCK" ] && ! all_units_done; then
      log "구현 단위 체크포인트가 전부 유효하지 않음 — worker 부터(첫 미완료 unit 에서 재개)"; STAGE=worker
    fi
    # Unit 정적 검사가 설정돼 있으면 완료 unit 마다 '현재 명령·현재 코드·현재 정책 입력으로 PASS' 증거가 있어야 review 이상으로 간다 — 완료 뒤 검사를 새로 설정했거나
    # 명령을 바꾼 경우, 검사 뒤 그 unit 의 코드나 검사 스크립트·규칙이 바뀐 경우 이전 완료·승인만으로 넘기지 않는다(scripts/fast-check.sh unit_check_evidence_current).
    # worker stage 가 워커 재호출 없이 그 unit 의 검사만 다시 돌린다(run_unit). 미설정이면 이 판정은 없다.
    if [ "$STAGE" != worker ] && [ -f "$UNITS_MANIFEST_LOCK" ] && unit_check_configured; then
      evidence_tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패(Unit 정적 검사 증거 확인)"
      for unit_id in $(unit_ids); do
        unit_check_evidence_current "$unit_id" "$evidence_tree" && continue
        log "unit $unit_id: 현재 코드·UNIT_CHECK_CMD 로 통과한 증거가 없음($UNIT_CHECK_EVIDENCE_WHY) — worker 부터(워커 재호출 없이 검사만 재실행)"; STAGE=worker; break
      done
    fi;;
esac
# verify 로 바로 가려면 approved.fingerprint 파일 존재만으론 부족하다 — 리뷰 체크포인트가 현재 계약·현재 작업 트리의
# 실제 APPROVE 리뷰를 가리켜야 한다(scripts/lib/contract/review.sh impl_approval_current). 아니면 리뷰 루프가 스스로 재개 지점을 고른다.
if [ "$STAGE" = verify ] && ! impl_approval_current; then
  log "구현 승인이 현재 작업 트리·계약에 대해 유효하지 않음 — review 부터"; STAGE=review
fi
# 프로젝트 빠른 검사가 설정돼 있으면 verify 로 바로 재개하지 않는다. 승인이 유효해도 그 승인 뒤에 검사 명령이 새로 설정됐거나 규칙 입력이 바뀌었을 수 있고,
# 과거 검사 PASS 를 캐시하지 않으므로(명령·설정·검사기·규칙 입력을 전부 지문에 넣어야 안전하다) 리뷰 루프를 지나게 한다 —
# 루프가 승인 재사용 직전에 검사를 다시 돌리고, 통과하면 리뷰어 호출 없이 승인을 재사용해 verify 로 온다. 미설정이면 종전 그대로다.
if [ "$STAGE" = verify ] && fast_check_configured; then
  log "프로젝트 빠른 검사 설정됨 — verify 로 바로 가지 않고 review 를 지난다(승인 재사용 전 검사 재실행, 승인이 유효하면 리뷰어 호출 없음)"; STAGE=review
fi
log "시작 stage: $STAGE (test_retries=$TEST_RETRIES, fast_check_retries=$FAST_CHECK_RETRIES)"

# ---------- 검사 설정 요약 · 필수 검사 (첫 모델 호출 전) ----------
# 선택 검사가 빠졌다는 사실을 실행 도중이 아니라 시작할 때 알 수 있게, 실제 게이트가 쓰는 같은 판정 함수(scripts/fast-check.sh 의 *_configured)로
# 유효 설정을 한 줄 출력한다. 출력은 stdout 전용이다 — 워커 프롬프트·검사 계획·정책 지문에 넣지 않는다.
# REQUIRED_CHECKS(config.sh, 선택)에 든 검사가 미설정이면 모델 호출 0회로 멈춘다. DONE 재실행·--finalize 는 이 지점 전에 끝나므로 영향이 없다.
# 셸에 남은 export 는 config.sh 의 NAME="${NAME:-기본값}" 줄을 이긴다. 값이 기본값과 다른 것만 보인다(알림 설정은 비밀일 수 있어 뺀다).
# 프로젝트 설정에 줄이 없는 이름은 이 버전의 템플릿에서 기본값을 읽는다 — 줄이 없는 설정도 환경 값이 쓰인다.
config_env_overrides() {
  local n d f out="" seen=" " tab tmpl="$FEATURE_SKILL_DIR/templates/project/config.sh"
  tab="$(printf '\t')"; [ -f "$tmpl" ] || tmpl="$FEATURE_SKILL_DIR/config.sh"
  for f in "$FEATURE_CONFIG_FILE" "$tmpl"; do
    while IFS="$tab" read -r n d; do
      case "$n" in ''|NTFY_*) continue;; esac
      case "$seen" in *" $n "*) continue;; esac
      [ "$f" = "$FEATURE_CONFIG_FILE" ] || ! grep -q "^$n=" "$FEATURE_CONFIG_FILE" || continue
      seen="$seen$n "
      case "$(declare -p "$n" 2>/dev/null)" in "declare -"*x*" $n="*) ;; *) continue;; esac
      [ "${!n}" = "$d" ] || out="$out${out:+ · }$n='${!n}'(config.sh '$d')"
    done < <(sed -n "s/^\([A-Z][A-Z0-9_]*\)=\"\\\${\1:-\([^}\"]*\)}\".*/\1$tab\2/p" "$f")
  done
  printf '%s' "$out"
}
check_settings_gate() {
  local name summary="" missing="" bad="" overridden
  overridden="$(config_env_overrides)"
  [ -z "$overridden" ] || log "[CONFIG] 환경 변수가 config.sh 의 값 대신 쓰인다: $overridden"
  for name in UNIT_CHECK FAST_CHECK RISK_VERIFY; do
    if check_configured_by_name "$name"; then summary="$summary $name=ENABLED"; else summary="$summary $name=SKIPPED"; fi
  done
  if [ "${BASELINE_CHECK:-1}" = 0 ]; then summary="$summary TEST=ENABLED LINT=ENABLED BASELINE=OFF"; else summary="$summary TEST=ENABLED LINT=ENABLED BASELINE=ENABLED"; fi
  log "[CHECKS]$summary | REQUIRED_CHECKS=${REQUIRED_CHECKS:-(없음)}"
  for name in ${REQUIRED_CHECKS:-}; do
    case "$name" in
      UNIT_CHECK|FAST_CHECK|RISK_VERIFY) check_configured_by_name "$name" || missing="$missing ${name}_CMD" ;;
      *) bad="$bad $name" ;;
    esac
  done
  [ -z "$bad" ] || env_error "config.sh REQUIRED_CHECKS 에 알 수 없는 값:$bad — 허용 값은 UNIT_CHECK FAST_CHECK RISK_VERIFY 다. 모델 호출 0회"
  [ -z "$missing" ] || env_error "필수 검사 미설정:$missing — config.sh REQUIRED_CHECKS 가 요구하는 검사 명령이 비어 있다. 명령을 채우거나 REQUIRED_CHECKS 에서 빼고 재실행. 모델 호출 0회"
}
check_configured_by_name() { # UNIT_CHECK|FAST_CHECK|RISK_VERIFY
  case "$1" in
    UNIT_CHECK) unit_check_configured ;;
    FAST_CHECK) fast_check_configured ;;
    RISK_VERIFY) risk_verify_configured ;;
    *) return 1 ;;
  esac
}
check_settings_gate

# ---------- native Agent 정의 사전 준비 (첫 모델 호출 전) ----------
# 역할을 처음 부르는 순간에 정의를 만들면, 세션 시작 때 없던 정의로 dispatch 해 'Agent type … not found' → DISPATCHING(실행 여부 불명)에 갇힌다.
# 그래서 native 로 라우팅되는 역할 전부의 정의를 여기서 한 번에 맞춰 쓰고, 이 Claude Code 프로세스(CLAUDE_PID)가 등록했다는 증거가 없으면
# Codex 검증자 같은 유료 호출보다 먼저 NEED_USER NATIVE_AGENT_RESTART_REQUIRED 로 멈춘다(scripts/native-agent-bridge.sh 의 native_definitions_preflight).
# 처리되지 않은 native 요청이 DISPATCHING 이후 상태면 건드리지 않는다. 요청 발행 직전의 같은 확인(native_definition_gate)은 그대로 남는다.
native_definitions_preflight || env_error "native Agent 정의를 준비하지 못했다(위 [FAIL] — 관리 표식 없는 같은 이름의 파일·템플릿 누락 등). 모델 호출 0회"

# ---------- 워커 호출 ----------
# run_worker 는 scripts/worker-invoke.sh 에 있다(본문 그대로 분리 — tests/worker-regression.sh 가 같은 경로로 production 워커 1회를 호출한다).
source "$SKILL_DIR/scripts/worker-invoke.sh"

# ---------- DONE 완료 푸시 알림 ----------
# notify_feature_done 은 scripts/notify-done.sh — done stage 의 write_state done DONE 직후 1회.
# 미설정·발송 실패는 DONE(exit 0)을 바꾸지 않고, 재발송은 notify-done.sent 마커와 "이미 DONE" 조기 종료가 막는다.
source "$SKILL_DIR/scripts/notify-done.sh"

# ---------- 프로젝트 빠른 검사 수정 턴(check-fix)의 진행 기록 · 재개 판정 ----------
# 수정 턴은 run_worker 가 돌아왔을 때만 끝난 것이다(index·manifest·기준선·write-set 게이트 + 결과 계약 + 세션 수용). 호출 도중 러너가 죽거나 게이트에서 멈춘 뒤
# 그대로 재실행하면, 리뷰 루프는 지금의 코드로 검사부터 다시 할 뿐이라 그 턴이 남긴 변경(범위 밖 수정 포함)이 사후 검사 없이 리뷰·DONE 까지 갈 수 있고,
# 위반이 남아 있으면 같은 수정 턴이 반쯤 적용된 편집 위에 다시 돈다. 그래서 호출 직전에 진행 기록($CHECK_FIX_PENDING, active)을 남기고,
# 러너를 시작할 때마다 stage 와 무관하게 모델 호출 0회로 판정한다(unit 워커의 재개 판정과 같은 근거: 결과 JSON + 실제 tree):
#   호출 전 tree 기록 없음 / 현재 tree == 호출 전 tree       → 그 턴은 아무것도 바꾸지 않았다. 기록을 닫는다(위반이 남아 있으면 같은 턴을 다시 불러도 안전).
#   tree 가 바뀌었는데 호출 후 tree 기록 없음(CLI 도중 중단)   → WORKER_OUTCOME_UNCERTAIN (자동 재호출·자동 원복 없음, 호출 전 tree 로 되돌린 뒤 재실행)
#   호출 전 tree → 현재 tree 사이에 feature-scope 밖 경로 변경 → SCOPE_VIOLATION (run_worker 의 write-set 검사를 재실행마다 다시 한다 — 원복 없음)
#   범위 안 변경 + 이번 호출의 유효한 결과 JSON               → DONE 이면 끝난 턴으로 확정(한도 계산·결과 합치기).
#                                                              UNDECIDED 면 이 턴의 미결정 체크포인트(doc-gap-resume.json)가 실제로 있는지 확인한다 — 있으면 사용자 결정 경로가 이어 받고,
#                                                              없으면(체크포인트 기록 전에 중단) 결과 JSON 에서 다시 기록해 NEED_USER(UNDECIDED) 로 멈춘다. 다시 기록할 수 없으면 WORKER_OUTCOME_UNCERTAIN
#   범위 안 변경 + 결과 없음/깨짐(undecided paths 무효 포함)   → WORKER_OUTCOME_UNCERTAIN
# 정상 종료한 턴은 그 자리에서 닫는다: DONE 은 check_fix_turn_accept, UNDECIDED 는 check_fix_pending_close_undecided(run_worker 가 체크포인트를 기록한 직후).
# 위 재개 판정은 '닫히기 전에 멈춘 실행'만 맡는다 — 사용자에게 미결정을 돌려준 뒤에도 진행 기록이 active 로 남아 doc-gap 재개와 겹치는 일이 없다.
# 확정은 멱등이다: 진행 기록이 호출 전 한도 값(retries_before)을 들고, 리뷰 입력 병합은 호출 전 worker-result.json 사본(<tag>-merge-base.json)에서 다시 만든다 —
# 확정 도중(한도 저장 뒤·기록 닫기 전) 러너가 죽어 같은 DONE 을 다시 확정해도 한도와 병합 결과는 한 번 반영한 것과 같다.
# 기록은 지우지 않고 active=false 로 닫는다. 이 파일을 지우거나 고쳐서 넘어가는 것은 복구가 아니다.
CHECK_FIX_PENDING="$WORK_DIR/check-fix.pending.json"
# 빠른 검사 수정 턴 재개(scripts/check-fix-resume.sh)
[ -f "$SKILL_DIR/scripts/check-fix-resume.sh" ] || env_error "스크립트 없음: check-fix-resume.sh (빠른 검사 수정 턴 재개) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/check-fix-resume.sh"
# ---------- native Agent 워커 요청의 재실행 pass (unit 밖 호출 지점: verify worker-fix · check-fix · review-gap) ----------
# 이 세 호출 지점은 1차 실행이 호출 직전까지의 기록(한도 증가·check-fix.pending·review-gap 실행 식별자·호출 전 tree)을 이미 남기고 exit 42 로 나갔다.
# 재실행에서 stage 선택과 각 단계의 재개 판정을 다시 태우면 Agent 가 바꾼 작업 트리를 '호출 중 중단'·'승인 지문 불일치'·'source 변경'으로 읽어
# 요청에 도달하지 못한다(검사·테스트를 다시 돌려 진단 로그와 한도가 달라지기도 한다). 그래서 진행 중인 요청이 이 지점들의 것이면
# 다른 판정보다 먼저 같은 호출 지점으로 돌아가 결과를 받고, 호출 뒤의 원래 처리(확정·단계 전환)를 그대로 한다. 한도는 run-state 에서 읽은 값 그대로다(다시 올리지 않는다).
# unit 안의 호출(worker / test-fix-NN)은 run_unit 이 같은 방식으로 처리한다. 결과가 아직 없으면 run_worker 가 같은 요청을 다시 제시하고 exit 42 로 나간다.
if native_worker_pending; then
  # 위의 판정이 합의 PASS 무효(design·impl 부터)로 내렸으면 남은 워커 요청 위로 stage 를 올리지 않는다 — 계약이 요청 발행 뒤 재합의가 필요하게 바뀌었다.
  # 그대로 올리면 재합의 게이트를 건너뛰고 옛 계약의 요청을 다시 내거나 그 결과를 받는다. 요청은 어떤 state 든 그대로 둔다(자동 폐기·재전송·수용 없음).
  case "$STAGE" in design|impl)
    stop_need_user NATIVE_PENDING_CONTRACT_STALE "처리되지 않은 native 워커 요청($(native_pending_field '.request_id'), 호출 지점 '$(native_pending_field '.slot')', state $(native_request_field '.state'))이 있는데 $STAGE 합의 PASS 가 현재 계약·원장·요청 출처에 대해 유효하지 않다 — 요청 발행 뒤 재합의가 필요한 변경이 들어왔다. 그 요청을 dispatch·수용하지 않았고 재합의 검증자도 부르지 않았다(모델 호출 0회). 결정 원장은 append-only 라 되돌릴 수 없다. 새 계약으로 가려면 사용자 결정 뒤 그 요청을 discard 하고(dispatch 된 요청이면 Agent 가 멈췄는지와 작업 트리가 호출 전 tree 인지 먼저 확인) 재실행해 $STAGE 부터 다시 합의한다";;
  esac
  nw_scope="$(native_worker_pending_scope)"; nw_tag="$(native_worker_pending_tag)"
  case "$nw_scope" in
    verify-fix)
      STAGE=verify; log "native 워커 요청 재실행 pass — verify worker-fix ($nw_tag)"
      RUN_TAG="$nw_tag" NATIVE_WORKER_SITE=verify-fix run_worker worker-fix.md
      STAGE=review;;   # 워커 수정 후 기존 승인은 무효 → 재리뷰 필수
    check-fix)
      STAGE=review; log "native 워커 요청 재실행 pass — 빠른 검사 수정 턴 ($nw_tag)"
      RUN_TAG="$nw_tag" NATIVE_WORKER_SITE=check-fix run_worker worker-check-fix.md
      check_fix_turn_accept "$nw_tag"
      STAGE=review;;
    review-gap)
      STAGE=doc-gap; log "native 워커 요청 재실행 pass — review-gap 워커"
      RUN_TAG=review-gap NATIVE_WORKER_SITE=review-gap run_worker worker-review-gap.md
      doc_gap_worker_run_done "$(cat "$WORK_DIR/review-gap-after.tree")" || env_error "doc-gap-resume.json 갱신 실패(review-gap 워커 완료 기록)"
      doc_gap_set_step REVIEW_PENDING "$(cat "$WORK_DIR/review-gap-after.tree")" || env_error "doc-gap-resume.json 갱신 실패"
      STAGE=review;;
    *) STAGE=worker;;   # unit 의 워커 턴 — worker 단계의 run_unit 이 받는다
  esac
fi
# 재개 지점이 어디든(review 든 doc-gap 이든) 모델·검사 호출 전에 판정한다
check_fix_pending_resolve
# 위험도별 검증이 git index 를 바꾸고 멈춘 뒤(INDEX_MODIFIED) index 가 그대로면, stage 와 무관하게 모델·검증 명령 0회로 다시 멈춘다. verify 진입까지 기다리면
# 바뀐 index 때문에 승인 지문이 어긋나 리뷰어부터 다시 부르게 되고, 실행 전후만 비교하는 재검증은 '이번에는 안 바꿨다'로 통과한다. 엔진도 실행 직전에 같은 판정을 한다.
if risk_verify_configured; then
  rv_ro_rc=0; check_readonly_violation_pending "$RISK_VERIFY_DIR" index || rv_ro_rc=$?
  case "$rv_ro_rc" in
    1) ;;
    0) stop_need_user RISK_VERIFY_ERROR "직전 위험도별 추가 검증(${RISK_VERIFY_CMD:-})이 읽기 전용 계약을 어겼고($CHECK_RO_KIND) 그 변경이 해소되지 않았다 — $CHECK_RO_DETAIL. 검증 명령·워커·리뷰어를 다시 부르지 않았고 TEST_CMD 도 실행하지 않았다(DONE 아님). index 를 검증 전 상태로 명시적으로 되돌리고 RISK_VERIFY_CMD 에서 git add 등 index 를 바꾸는 동작을 뺀 뒤 재실행(stage $STAGE 재개 전 전역 검사, 자동 복구 없음 — 기록을 지우거나 고쳐서 넘기지 않는다)";;
    *) env_error "직전 위험도별 추가 검증의 읽기 전용 위반 복구 여부를 판정하지 못함(지문·표식 기록 실패)";;
  esac
fi
# unit 실행·검증(scripts/unit-run.sh)
[ -f "$SKILL_DIR/scripts/unit-run.sh" ] || env_error "스크립트 없음: unit-run.sh (unit 실행·검증) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/unit-run.sh"


# ---------- 합의 단계 사용자 에스컬레이션 안내 ----------
consensus_failure_note() { [ ! -s "$WORK_DIR/consensus-failure.txt" ] || printf ' — %s' "$(cat "$WORK_DIR/consensus-failure.txt")"; }   # 합의 루프가 이번 실행에 남긴 실패 사유
# 합의 루프가 exit 2 로 돌아왔을 때의 NEED_USER detail. 사용자 에스컬레이션(WAITING_USER)이면 답 없는 blocker 를 채운 --record-decision 입력을 끝에 준다.
# 그 외 exit 2(DESIGNER_SCOPE_VIOLATION 등)는 에스컬레이션 체크포인트가 없으므로 state.json 을 보라는 안내만 한다.
escalation_detail() { # target docs
  if [ "$(user_escalation_step "$1")" != WAITING_USER ]; then printf '%s' "$WORK_DIR/state.json 의 status 와 사유를 확인$(jq -r '.detail // empty | " — " + .' "$WORK_DIR/state.json")"; return 0; fi
  local unanswered open_questions
  unanswered="$(user_escalation_unanswered "$1" | paste -sd, -)"
  open_questions="$(jq -r --arg ids "$unanswered" '
    ($ids | split(",")) as $open |
    [.issues[] | .id as $id | select($open | index($id)) |
       "[\(.id)] (\(.action)) \(.question)" + (if (.options|length)>0 then " (options: \(.options|join(" | ")))" else "" end)]
      | join(" ; ")' "$(user_escalation_file "$1")")"
  printf '%s' "사용자 결정이 최종이다 — 아래 **아직 답 없는** blocker의 사용자 결정을 --record-decision 으로 원장 $ROOT/$DECISIONS_JOURNAL 에 기록하고(검증자 요구를 기각하는 것도 답이다. 플레이스홀더 답은 거부된다) 결정 내용을 $2 에 계약 초안(--contract-draft)으로 반영한 뒤(ASK_USER 는 그 절이 발생 시점과 같으면 수리되지 않는다) 재실행하면 $1 검증자·디자이너를 다시 부르지 않고 다음 단계로 간다(USER_RESOLVED — 검증자 PASS 아님). 답이 일부만 있으면 모델 호출 0회로 다시 멈춘다. request 절·상위 절·범위(파생 scope·units)·conventions 를 함께 바꾸면 이 우회 대상이 아니라 Round 1 부터 재합의한다. 체크포인트·리뷰 JSON 을 손으로 고치지 않는다. 답 없는 blocker: ${unanswered:-없음}.$(user_escalation_docs_synced "$1" || printf ' 계약 미반영: %s 가 발생 시점과 같다 — ASK_USER 의 선택을 반영해야 한다.' "$2") 항목: ${open_questions:-없음}.$([ -z "$unanswered" ] || printf ' %s' "$(decision_record_guide ESCALATION "$1")")"
}
consensus_exit0_note() { # target — exit 0 이 검증자 PASS 인지 사용자 수리인지 로그에 남긴다(둘은 다른 provenance)
  [ "$(jq -r '.status // ""' "$WORK_DIR/state.json" 2>/dev/null)" != USER_RESOLVED ] \
    || log "$1 단계: 사용자 수리(USER_RESOLVED, $(user_escalation_field "$1" '.reason'), blocker $(user_escalation_field "$1" '[.issues[].id] | join(",")')) — 검증자 PASS 아님, $(user_escalation_file "$1")"
}

# ---------- 기준선 사전 검사(기본 켜짐 — config.sh BASELINE_CHECK=0 이면 끔) — 첫 유료 호출 전·워커 진입 때, 모델 0회 ----------
# 워커가 코드를 바꾸기 전의 tree 에서 TEST_CMD 와 LINT_CMD 를 한 한도 안에서 따로 돌리고(TEST_CMD 가 실패해도 LINT_CMD 를 돌린다) 명령마다 결과를 baseline-check.json 에 남긴다.
# 이미 실패하는 검사·도구 누락·검사가 만드는 부산물(작업 트리·index 변경)을 구현 실패와 섞이기 전에 드러내고, 유료 호출 전에 멈춘다. 작업 트리·index·설정을 고치거나 되돌리지 않는다.
# 워커 진입 전(EARLY)에는 tree·index·두 명령·환경 키·ignored 입력 digest 가 모두 같은 PASS 기록만 재사용한다. worktree 밖 입력(설치된 도구 등)은 확인할 수 없으므로
# 워커 진입(WORKER_ENTRY)에서는 재사용 없이 늘 다시 돌고, 그 기록이 워커 진입·귀속 판단의 근거다.
baseline_check_run() { # phase(EARLY|WORKER_ENTRY) tree — 그 tree 에서 기준선을 돌린다(EARLY 는 같은 신원의 PASS 기록이 있으면 건너뛴다). PASS 가 아니면 멈춘다
  local phase="$1" tree_before="$2" record="$WORK_DIR/baseline-check.json" env_key digest digest_note tree_after index_before index_after
  local bc_log status_file limit run_outcome run_cause last="" name var cmd line rc st cause test_json="" lint_json="" cmd_json status detail changed cmd_lines="" failed=""
  mkdir -p "$WORK_DIR/baseline-check" || env_error "기준선 사전 검사 로그 디렉터리 생성 실패"
  env_key="$(baseline_env_fingerprint)" || env_error "기준선 사전 검사 환경 키 계산 실패"
  if digest="$(baseline_ignored_digest)"; then
    digest_note="worktree 의 ignored 파일($WORK_DIR 제외) 종류·경로·내용 digest"
  else
    digest_note="ignored 입력 digest 를 계산하지 못했다($digest) — 이 기록은 재사용하지 않는다"; digest=""
  fi
  index_before="$(compute_index_fingerprint)" || env_error "기준선 사전 검사 전 index 지문 계산 실패"
  if [ "$phase" = EARLY ] && [ -n "$digest" ] && [ -f "$record" ] \
     && jq -e --argjson v "$BASELINE_RECORD_VERSION" --arg t "$tree_before" --arg tc "$TEST_CMD" --arg lc "$LINT_CMD" --arg ek "$env_key" --arg d "$digest" --arg ib "$index_before" \
          '.version == $v and .status == "PASS" and .tree == $t and .commands.test.command == $tc and .commands.lint.command == $lc and .env_key == $ek and .ignored_digest == $d and .index_before == $ib and .index_after == $ib' \
          "$record" >/dev/null 2>&1; then
    log "기준선 사전 검사 생략 — tree·index·TEST_CMD·LINT_CMD·환경 키·ignored 입력이 모두 같은 PASS 기록이 있다($record). 워커 진입 때 다시 돈다"
    return 0
  fi
  bc_log="$WORK_DIR/baseline-check/$(date '+%Y%m%d-%H%M%S').log"; [ ! -e "$bc_log" ] || bc_log="${bc_log%.log}-$$.log"
  status_file="${bc_log%.log}.status"
  : > "$status_file" || env_error "기준선 사전 검사 상태 파일 생성 실패: $status_file"
  limit="${VERIFY_TIMEOUT_SEC:-3600}"
  log "기준선 사전 검사($phase, 모델 0회): TEST_CMD=$TEST_CMD · LINT_CMD=$LINT_CMD (tree ${tree_before:0:12}, 합산 한도 ${limit}s, 로그 $bc_log)"
  # 두 명령은 위치 인자로 넘겨 다시 인용하지 않는다. 감싸는 셸은 TERM 을 미뤄 안쪽 명령이 정리를 마칠 때까지 그룹 리더로 남고, TERM 을 받았으면 LINT_CMD 를 시작하지 않는다
  set +e
  bounded_group_run baseline-check "$limit" 10 "${bc_log%.log}.timeout" "$bc_log" "$PWD" \
    env "${BASELINE_ENV_UNSET_ARGS[@]}" bash -c 'trap "stop=1" TERM; stop=0
      echo "start test" >> "$3"; bash -o pipefail -c "$1"; rc=$?; echo "exit test $rc" >> "$3"
      [ "$stop" = 0 ] || exit "$rc"
      echo "[$(date "+%F %T")] [feature-run] 린트: $2"; echo "start lint" >> "$3"; bash -o pipefail -c "$2"; lrc=$?; echo "exit lint $lrc" >> "$3"
      [ "$rc" = 0 ] || exit "$rc"; exit "$lrc"' baseline "$TEST_CMD" "$LINT_CMD" "$status_file"
  set -e
  test_outcome_classify; run_outcome="$TEST_OUTCOME"; run_cause="$TEST_OUTCOME_CAUSE"
  ! grep -qx 'start test' "$status_file" || last=test
  ! grep -qx 'start lint' "$status_file" || last=lint
  for name in test lint; do
    case "$name" in test) var=TEST_CMD; cmd="$TEST_CMD";; lint) var=LINT_CMD; cmd="$LINT_CMD";; esac
    if ! grep -qx "start $name" "$status_file"; then st=NOT_RUN; cause=not_started; rc=null
    elif line="$(grep -m1 "^exit $name " "$status_file")"; then
      rc="${line##* }"
      BOUNDED_TIMED_OUT=0 BOUNDED_GROUP_CLEANUP=not_applicable BOUNDED_EXIT_CODE="$rc" test_outcome_classify
      st="$TEST_OUTCOME"; cause="$TEST_OUTCOME_CAUSE"
    else st=TIMEOUT; cause=no_exit_recorded; rc=null
    fi
    # 한도 실행의 결과가 기록된 종료 코드보다 앞선다 — 감시자가 끝냈으면 마지막으로 시작한 명령은 무엇을 기록했든 TIMEOUT 이다
    if [ "$run_outcome" = TIMEOUT ] && [ "$run_cause" = watchdog ] && [ "$name" = "$last" ]; then st=TIMEOUT; cause=watchdog; fi
    cmd_json="$(jq -nc --arg command "$cmd" --arg status "$st" --arg cause "$cause" --argjson rc "$rc" \
      '{command:$command, status:$status, cause:(if $cause == "" then null else $cause end), exit_code:$rc}')" || env_error "기준선 사전 검사 명령 기록 생성 실패"
    case "$name" in test) test_json="$cmd_json";; lint) lint_json="$cmd_json";; esac
    cmd_lines="$cmd_lines${cmd_lines:+, }$var $st(exit $rc${cause:+, 원인 $cause})"
    [ "$st" != FAIL ] || failed="$failed $var"
  done
  tree_after="$(snapshot_worktree_tree)" || env_error "기준선 사전 검사 뒤 작업 트리 스냅샷 실패"
  index_after="$(compute_index_fingerprint)" || env_error "기준선 사전 검사 뒤 index 지문 계산 실패"
  if [ "$tree_after" != "$tree_before" ] || [ "$index_after" != "$index_before" ]; then status=BYPRODUCT
  elif [ "$run_cause" != watchdog ] && [ "$(jq -r .status <<< "$test_json")" = PASS ] && [ "$(jq -r .status <<< "$lint_json")" = PASS ]; then status=PASS
  elif [ "$run_cause" = watchdog ] || jq -e --argjson t "$test_json" --argjson l "$lint_json" -n '[$t.status, $l.status] | any(. == "TIMEOUT" or . == "INCONCLUSIVE" or . == "NOT_RUN")' >/dev/null; then status=INCONCLUSIVE
  else status=FAIL
  fi
  jq -n --argjson v "$BASELINE_RECORD_VERSION" --arg status "$status" --arg phase "$phase" --argjson pid "$$" --argjson test "$test_json" --argjson lint "$lint_json" \
     --argjson timed_out "$([ "$BOUNDED_TIMED_OUT" = 1 ] && echo true || echo false)" --arg gc "$BOUNDED_GROUP_CLEANUP" --arg tree "$tree_before" --arg after "$tree_after" \
     --arg ib "$index_before" --arg ia "$index_after" --arg ek "$env_key" --arg d "$digest" --arg dn "$digest_note" \
     --arg unverified "설치된 도구·시스템 상태 같은 worktree 밖 입력은 확인하지 않았다(상속된 환경 변수는 env_key 로 묶는다) — 워커 진입 때 다시 검사한다" \
     --arg log "$bc_log" --argjson limit "$limit" --arg now "$(date '+%FT%T%z')" \
    '{version:$v, status:$status, phase:$phase, runner_pid:$pid, commands:{test:$test, lint:$lint}, timed_out:$timed_out, group_cleanup:$gc,
      tree:$tree, tree_after:$after, index_before:$ib, index_after:$ia, env_key:$ek, ignored_digest:(if $d == "" then null else $d end), ignored_digest_note:$dn,
      unverified:$unverified, log:$log, timeout_sec:$limit, checked_at:$now}' \
    > "$record.tmp" && mv "$record.tmp" "$record" || env_error "기준선 사전 검사 기록 저장 실패"
  detail="명령별 결과: $cmd_lines. 로그 $bc_log, 기록 $record(단계 $phase), 합산 한도 ${limit}s. 모델은 아직 한 번도 부르지 않았다"
  if [ "$status" = BYPRODUCT ]; then
    changed=""
    [ "$tree_after" = "$tree_before" ] || changed="작업 트리 ${tree_before:0:12} → ${tree_after:0:12}: $(git diff-tree -r --name-status --no-renames "$tree_before" "$tree_after" | head -20 | paste -sd';' -)"
    [ "$index_after" = "$index_before" ] || changed="${changed:+$changed / }git index 변경(스테이지된 내용·모드 또는 인덱스 플래그가 검사 전과 다름)"
    stop_need_user BASELINE_CHECK_BYPRODUCT "기준선 사전 검사(TEST_CMD·LINT_CMD)가 작업 트리나 index 를 바꿨다($changed) — 검사 부산물이 gitignore 되지 않으면 워커 변경·범위 검사와 섞인다. 되돌리지 않았다. 부산물을 gitignore 하거나 검사가 쓰지 않게 고친 뒤 작업 트리·index 를 정리하고 재실행. $detail"
  fi
  case "$status" in
    PASS) log "기준선 사전 검사 PASS($phase) — $cmd_lines, 기록 $record"; return 0;;
    FAIL) stop_need_user BASELINE_CHECK_FAILED "워커가 코드를 바꾸기 전의 기준선에서 이미 실패하는 검사:$failed — 이 상태로 진행하면 기존 실패가 구현 실패·수정 턴으로 섞인다. $detail. 아무것도 바꾸지 않았다(범위 확장·원복·통과 처리 없음). 선택지: ① 워커 전에 피처 worktree 에서 실패를 고친다 — 다음 실행이 새 tree 를 다시 검사하고 그 수정은 피처 diff 에 들어간다 ② 그 수정을 합의 전에 정상 계약 절차로 계약 범위에 넣는다 ③ 최종 verify 는 그대로 통과해야 함을 알고 BASELINE_CHECK=0 으로 이 검사를 끈다";;
    *) stop_need_user BASELINE_CHECK_INCONCLUSIVE "기준선 사전 검사를 끝까지 돌리지 못했다(통과로 세지 않음) — 도구·의존성·설정 누락이나 시간 한도 같은 환경 문제로 보인다(피처 worktree 의 gitignore 입력은 복사되지 않는다). $detail. 환경을 고친 뒤 재실행";;
  esac
}

if [ "${BASELINE_CHECK:-1}" != 0 ] && [ ! -f "$WORK_DIR/worker-baseline.tree" ]; then
  case "$STAGE" in
    design|impl) baseline_tree="$(snapshot_worktree_tree)" || env_error "기준선 사전 검사 전 작업 트리 스냅샷 실패"
                 baseline_check_run EARLY "$baseline_tree";;
  esac
fi
# ---------- 상태 기계 ----------
while :; do
  write_state "$STAGE" RUNNING "" ""
  case "$STAGE" in

    design)
      : > "$WORK_DIR/consensus-failure.txt" || env_error "합의 실패 사유 파일 초기화 실패"
      set +e; FEATURE_RELEASE_VERIFIED_BY="$$" bash "$SKILL_DIR/scripts/consensus-loop.sh" design; rc=$?; set -e
      native_propagate_rc "$rc"
      case $rc in
        0) consensus_exit0_note design
           # design 이 처음 accepted 되는 순간(PASS·USER_RESOLVED 모두 이 분기) request 절을 동결한다 — 이미 있으면 바꾸지 않는다
           contract_request_freeze || env_error "request 동결 기록 실패($CONTRACT_STATE)"
           STAGE=impl;;
        2) stop_need_user "$(jq -r '.status' "$WORK_DIR/state.json" | sed 's/MAX_ROUNDS_EXCEEDED/MAX_ROUNDS/')" "설계 합의 중단 — ASK_USER 면 해당 이슈의 user_question·options 를, 그 외엔 state.json.review 의 쟁점을 사용자에게 보고. $(escalation_detail design '정본의 design 절')";;
        *) env_error "consensus-loop design 실패 (exit $rc)$(consensus_failure_note)";;
      esac;;

    impl)
      # 구현 계약은 정본의 IMPL 절이다 — 설계만 합의된 정본(stage DESIGN)이면 오케스트레이터가 초안으로 IMPL 레코드를 더한다. 검증자를 부르기 전에 전체를 검사한다(모델 0회).
      [ "$(contract_stage)" = IMPL ] \
        || stop_need_docs IMPL_DOCS_MISSING "합의된 설계의 정본(stage DESIGN)에 구현 계약이 없다 — feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --contract-draft 로 초안($ROOT/$CONTRACT_DRAFT)을 받아 implementation·approach·units 레코드를 더하고 stage IMPL 로 올린 뒤 재실행(템플릿 $SKILL_DIR/templates/feature-contract.toon)"
      contract_feature_id_required
      contract_rc=0; contract_stage_gate IMPL "$CONTRACT_FEATURE_ID" || contract_rc=$?
      case "$contract_rc" in
        0) ;;
        1) stop_need_docs CONTRACT_INVALID "계약 정본이 impl 게이트(check --stage IMPL)를 통과하지 못했다(검증자 호출 전, 모델 0회): $CONTRACT_GATE_DETAIL — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
        *) env_error "계약 impl 게이트 검사 실패($CONTRACT_FILE)";;
      esac
      : > "$WORK_DIR/consensus-failure.txt" || env_error "합의 실패 사유 파일 초기화 실패"
      set +e; FEATURE_RELEASE_VERIFIED_BY="$$" bash "$SKILL_DIR/scripts/consensus-loop.sh" impl; rc=$?; set -e
      native_propagate_rc "$rc"
      case $rc in
        0) consensus_exit0_note impl
           # 상위 계약이 정상 재합의로 다시 확정됐다 — 그 전 문서 위에서 기록된 pending gap 은 밑바탕이 달라졌으므로 재개 대상이 아니다(SUPERSEDED 로 보존).
           # 그 unit 은 변경 계약으로 다시 돈다. 옛 doc-gap-resume.json 으로 이 재합의를 건너뛰거나, 재합의 뒤 옛 gap 대기로 되돌아가지 않는다.
           if doc_gap_pending && ! doc_gap_base_consensus_valid; then
             log "impl 재합의 완료 — 이전 문서 위의 pending gap($(doc_gap_next_step), $(doc_gap_field '[.gaps[].key] | join(",")'))을 SUPERSEDED 로 남긴다"
             doc_gap_supersede "impl 재합의로 밑바탕 문서가 다시 확정됨" || env_error "doc-gap-resume.json 갱신 실패"
           fi
           STAGE=worker;;
        2) stop_need_user "$(jq -r '.status' "$WORK_DIR/state.json" | sed 's/MAX_ROUNDS_EXCEEDED/MAX_ROUNDS/')" "구현 문서 합의 중단 — ASK_USER 면 해당 이슈의 user_question·options 를, 그 외엔 state.json.review 의 쟁점을 사용자에게 보고. $(escalation_detail impl '정본의 implementation·approach 절')";;
        *) env_error "consensus-loop impl 실패 (exit $rc)$(consensus_failure_note)";;
      esac;;

    worker)
      if [ -n "$BRANCH" ] && [ "$(git rev-parse --abbrev-ref HEAD)" != "$BRANCH" ]; then
        git rev-parse --verify -q "$BRANCH" >/dev/null && git checkout "$BRANCH" || git checkout -b "$BRANCH"
      fi
      # 실행 projection(feature-scope.json·implementation-units.json)은 계약 정본에서 만든다(설계 4.9) — write-set 검사·리뷰 diff·승인 지문의 기준.
      # lock 이 없으면 결과가 다를 때 원본을 다시 쓴다. lock 이 있으면 원본·lock 을 쓰지 않고, 결과가 원본과 다르면 그 파일의 기존 사유로 멈춘다(재생성으로 가리지 않는다).
      contract_feature_id_required
      projection_dir="$WORK_DIR/.projection"
      # DOC_GAP 범위 확장으로 적용된 경로(설계 4.9·4.11)는 projection 에 합집합으로 들어간다 — 확장이 쓴 원본·lock 과 같은 바이트가 된다
      mkdir -p "$projection_dir" && doc_gap_scope_extensions_json > "$projection_dir/scope-extensions.json" || env_error "적용된 범위 확장 목록 기록 실패"
      projection_ext=""; [ "$(jq 'length' "$projection_dir/scope-extensions.json")" = 0 ] || projection_ext="$projection_dir/scope-extensions.json"
      projection_out="$(contract_project "$projection_dir" "$projection_ext" 2>&1)" && projection_rc=0 || projection_rc=$?
      case "$projection_rc" in
        0) ;;
        2) stop_need_docs CONTRACT_INVALID "계약 정본에서 실행 projection 을 만들 수 없다(워커 호출 전, 모델 0회): $(printf '%s' "$projection_out" | awk 'NR <= 20' | paste -sd' ' -) — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
        *) env_error "계약 projection 생성 실패: $projection_out";;
      esac
      for projection_pair in "$FEATURE_SCOPE_FILE|$FEATURE_SCOPE_LOCK|SCOPE_MANIFEST_CHANGED" "$UNITS_MANIFEST_FILE|$UNITS_MANIFEST_LOCK|UNITS_MANIFEST_CHANGED"; do
        projection_file="${projection_pair%%|*}"; projection_lock="${projection_pair#*|}"; projection_reason="${projection_lock#*|}"; projection_lock="${projection_lock%|*}"
        ! cmp -s "$projection_dir/$(basename "$projection_file")" "$projection_file" || continue
        projection_orphans="$(doc_gap_orphaned_extensions "$projection_dir/feature-scope.json")"
        [ ! -f "$projection_lock" ] || stop_need_user "$projection_reason" "$(basename "$projection_file") 가 지금 계약 정본의 projection 과 다르다 — 워커 진입 때 확정한 $(basename "$projection_lock") 뒤에 원본을 손으로 고쳤거나, 계약의 unit·IMP changes·targeted test 가 바뀌었다. 원본·lock 을 다시 쓰지 않았다. 의도한 범위·분할 변경이면 lock 을 지우고 재실행(impl 재합의 후 새 lock 확정 — spec 이 그대로인 unit 의 완료 체크포인트는 유지된다), 아니면 계약·원본을 lock 당시로 되돌린 뒤 재실행. 어느 쪽이 맞는지 파이프라인이 정하지 않는다${projection_orphans:+. [원인 후보] 원장에 사용자가 승인한 DOC_GAP 범위 확장 경로가 지금 gap 체크포인트에도 정본 projection 에도 없다: $projection_orphans — doc-gap-resume.json 을 archive 로 옮긴 명시 재시작 뒤라면 그 경로는 체크포인트와 함께 빠졌다. 유지하려면 사용자 결정 뒤 그 경로를 남은 unit 전용 IMP 의 changes 로 옮긴 초안을 수용한다(references/pitfalls.md 의 DOC_GAP 재시작 항목)}"
        cp "$projection_dir/$(basename "$projection_file")" "$projection_file.tmp" && mv "$projection_file.tmp" "$projection_file" || env_error "projection 기록 실패: $projection_file"
        log "계약 projection 갱신: $projection_file"
      done
      feature_scope_valid_file "$FEATURE_SCOPE_FILE" || env_error "feature-scope.json 형식 오류 — version $FEATURE_SCOPE_VERSION, files/new_file_roots 중 하나 이상, canonical 상대 경로(선행 ./ · 후행 / · '..' 금지)"
      # 원본을 lock 사본으로 확정한다. 이미 lock 이 있는데 원본과 다르면 사용자가 범위를 바꾼 것 — 어느 쪽이 맞는지 파이프라인이 정하지 않는다.
      # set -e 아래에서는 `f; rc=$?` 가 f 실패 시 바로 종료한다 — if/else 로 받아야 stop_need_user 에 도달한다
      if lock_feature_scope; then :; else
        lock_rc=$?
        case "$lock_rc" in
          2) stop_need_user SCOPE_MANIFEST_CHANGED "feature-scope.json 이 워커 진입 시 확정한 feature-scope.lock.json 과 다름. 의도한 범위 변경이면 lock 을 지우고 재실행(impl 재합의 후 새 lock 확정), 아니면 원본을 lock 과 같게 되돌린 뒤 재실행";;
          *) env_error "feature-scope.lock.json 생성 또는 확인 실패";;
        esac
      fi
      [ -f "$FEATURE_SCOPE_LOCK" ] && log "피처 범위 lock: $FEATURE_SCOPE_LOCK ($(jq -c '{files:(.files|length), roots:((.new_file_roots // [])|length)}' "$FEATURE_SCOPE_LOCK"))"
      # 워커 진입 직전 작업 트리를 기준선으로 한 번만 기록한다(같은 피처 동안 재사용, --new 가 아카이브).
      # 리뷰 diff 는 HEAD 가 아니라 이 기준선 대비다 — 피처 이전의 미커밋 변경을 이번 작업으로 오인하지 않는다.
      # 이 기준선은 '시점'의 증거이지 변경 '소유자'의 증거가 아니다 — 기준선 이후 변경을 근거로 원복하지 않는다(범위 밖 변경은 보존 후 중단).
      # 기준선 사전 검사가 켜져 있으면 이 tree 에서 재사용 없이 다시 돌리고, PASS 뒤에만 기준선을 기록한다(그 밖의 결과는 워커 호출 전에 멈추고 기준선을 남기지 않는다)
      if [ ! -f "$WORK_DIR/worker-baseline.tree" ]; then
        entry_tree="$(snapshot_worktree_tree)" || env_error "워커 진입 기준선 tree 계산 실패"
        [ "${BASELINE_CHECK:-1}" = 0 ] || baseline_check_run WORKER_ENTRY "$entry_tree"
        printf '%s\n' "$entry_tree" > "$WORK_DIR/worker-baseline.tree.tmp" && mv "$WORK_DIR/worker-baseline.tree.tmp" "$WORK_DIR/worker-baseline.tree" \
          || env_error "워커 진입 기준선 tree 기록 실패"
        log "워커 진입 기준선 tree: $(cat "$WORK_DIR/worker-baseline.tree")"
      fi
      # ---------- 구현 단위 직렬 실행 ----------
      # manifest 검증 → unit scope ⊆ 전체 범위(lock) → lock 확정 → units 순서대로 run_unit → 결과 합치기. 러너는 순서를 바꾸거나 건너뛰지 않는다.
      units_manifest_valid_file "$UNITS_MANIFEST_FILE" || env_error "$ROOT/$UNITS_MANIFEST_FILE(계약 projection) 형식 오류 — schemas/implementation-units.schema.json(version $UNITS_MANIFEST_VERSION)과 다르다"
      outside="$(units_scope_outside_global "$UNITS_MANIFEST_FILE" "$FEATURE_SCOPE_LOCK")"
      [ -z "$outside" ] || stop_need_docs IMPL_DOCS_MISSING "unit scope 가 feature-scope.lock.json 범위 밖($(printf '%s' "$outside" | paste -sd, -)) — unit scope 는 전체 범위의 부분집합이어야 한다. implementation-units.json(또는 feature-scope.json) 을 고친 뒤 재실행(impl 재합의)"
      if lock_units_manifest; then :; else
        lock_rc=$?
        case "$lock_rc" in
          2) stop_need_user UNITS_MANIFEST_CHANGED "implementation-units.json 이 워커 진입 시 확정한 implementation-units.lock.json 과 다름. 의도한 분할 변경이면 lock 을 지우고 재실행(impl 재합의 후 새 lock 확정 — spec 이 그대로인 unit 의 완료 체크포인트는 유지된다), 아니면 원본을 lock 과 같게 되돌린 뒤 재실행. 어느 쪽이 맞는지 파이프라인이 정하지 않는다";;
          *) env_error "implementation-units.lock.json 생성 또는 확인 실패";;
        esac
      fi
      log "구현 단위 lock: $UNITS_MANIFEST_LOCK ($(jq -r '[.units[].id] | length' "$UNITS_MANIFEST_LOCK") units: $(unit_ids | paste -sd' ' -))"
      contract_rc=0; contract_change_rebase_complete || contract_rc=$?
      case "$contract_rc" in
        0) ;;
        3) stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL";;
        *) env_error "승인된 lock 재확정 기록(contract-change/applied/*/manifests-rebase.json) 갱신 실패";;
      esac
      # G2: 워커 진입 전 계약 전체를 기준선 tree 위에서 다시 검사하고(근거 줄 범위·targeted test argv 경로), 영향 확정이 필요한 unit 을 워커 호출 전에 정리한다 — 모델 0회
      contract_rc=0; contract_stage_gate IMPL "$CONTRACT_FEATURE_ID" "$(cat "$WORK_DIR/worker-baseline.tree")" || contract_rc=$?
      case "$contract_rc" in
        0) ;;
        1) stop_need_docs CONTRACT_INVALID "계약 정본이 워커 진입 게이트(check --stage IMPL --baseline-tree)를 통과하지 못했다(워커 호출 전, 모델 0회): $CONTRACT_GATE_DETAIL — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
        *) env_error "계약 워커 진입 게이트 검사 실패($CONTRACT_FILE)";;
      esac
      units_contract_preflight apply
      unit_check_policy_preflight
      while :; do
        for unit_id in $(unit_ids); do
          chain_unit_work_started=""; chain_restart_units=""
          if [ -n "$CHAIN_RECOVERY_PLAN" ]; then
            if unit_done_valid "$unit_id"; then
              recovery_rc=0; chain_recovery_catch_up "$unit_id" || recovery_rc=$?
              [ "$recovery_rc" = 0 ] || chain_recovery_stop_verdict "$unit_id" "$recovery_rc" PROGRESS_MISMATCH "$(chain_recovery_result_dir)/progress.json" "$WORK_DIR/units/$unit_id/done-tree.json"
              [ "$recovery_rc" = 0 ] || stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 직전 복구 완료의 증거를 확인할 수 없습니다."
            else
              recovery_rc=0; chain_recovery_source_permitted "$unit_id" || recovery_rc=$?
              if [ "$recovery_rc" = 1 ] && { [ -e "$(native_pending_file)" ] || [ -L "$(native_pending_file)" ]; }; then chain_recovery_stop_verdict "$unit_id" 1 NATIVE_REQUEST_PENDING "$(native_pending_file)"
              elif [ "$recovery_rc" != 0 ]; then chain_recovery_stop_verdict "$unit_id" "$recovery_rc" SOURCE_CHANGED "$(chain_recovery_result_dir)/plan.json" "$(chain_recovery_result_dir)/progress.json"; fi
              if [ "$recovery_rc" = 0 ] && read -r recovery_mode recovery_link < <(chain_recovery_loop_link "$unit_id"); then
                chain_recovery_stop_at "$unit_id" "$recovery_mode" 1 RECORD_SYMLINKED "$recovery_link"
                stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 복구 기록 경로가 링크로 바뀌었습니다. 링크를 따라 쓰지 않았고 워커·검사 호출은 시작하지 않았습니다. $(chain_recovery_verdict_text)"
              fi
              [ "$recovery_rc" = 0 ] || stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 소스가 승인하거나 마지막으로 검증한 복구 상태와 다릅니다. 작업은 보존했고 워커·검사 호출은 시작하지 않았습니다."
              chain_unit_work_started=1
            fi
          fi
          run_unit "$unit_id"
          [ -z "$chain_restart_units" ] || continue 2
          if [ -n "$CHAIN_RECOVERY_PLAN" ] && [ -n "$chain_unit_work_started" ]; then
            recovery_rc=0; chain_recovery_progress_record "$unit_id" || recovery_rc=$?
            [ "$recovery_rc" = 0 ] || chain_recovery_stop_verdict "$unit_id" "$recovery_rc" PROGRESS_MISMATCH "$(chain_recovery_result_dir)/progress.json" "$WORK_DIR/units/$unit_id/done.json"
            [ "$recovery_rc" = 0 ] || stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 현재 복구 진도와 증거를 확정하지 못했습니다."
          fi
        done
        # 같은 실행 안에서 앞 unit 의 계약이 바뀌었을 수 있다 — 전체 review 로 넘기기 전에 모든 완료 체크포인트를 현재 계약으로 다시 본다
        require_units_contract_current review
        recovery_finish_rc=0
        if [ -n "$CHAIN_RECOVERY_PLAN" ]; then
          chain_recovery_finish_units || recovery_finish_rc=$?
          case "$recovery_finish_rc" in
            0) ;;
            3) continue;; # one formerly provisional unit became invalid; retire and rerun it
            *) chain_recovery_stop_verdict "" 1 FINAL_CHECK_UNSETTLED "$(chain_recovery_result_dir)"
               stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 완료 기록을 확정하지 못했습니다. 리뷰와 최종 검증으로 넘기지 않았습니다. $(chain_recovery_verdict_text)";;
          esac
        fi
        break
      done
      # 모든 unit 완료 → unit 별 워커 결과를 전체 review 입력(worker-result.json)으로 합친다. 최종 품질 승인은 여기가 아니라 전체 review/verify 다.
      { for unit_id in $(unit_ids); do cat "$WORK_DIR/units/$unit_id/worker-result.json"; done; } \
        | jq -s '{status:"DONE", undecided:[], delegated_choices:(map(.delegated_choices[])), tests:(map(.tests[])), context_updates:{upsert:[],remove:[]}}' > "$WORKER_RESULT.tmp" \
        && mv "$WORKER_RESULT.tmp" "$WORKER_RESULT" || env_error "unit 결과 합치기 실패"
      log "모든 구현 단위 완료 (delegated_choices $(jq '.delegated_choices|length' "$WORKER_RESULT")건) — 전체 review 로"
      # unit 워커 DOC_GAP 을 사용자가 해결한 뒤 그 unit 부터 다시 돌아 전부 끝났다 → 사용자 해결 provenance 는 RESOLVED 로 남는다(지문은 그대로 유효)
      if [ "$(doc_gap_next_step)" = WORKER_PENDING ] && [ -n "$(doc_gap_field '.unit_id')" ]; then doc_gap_set_step RESOLVED || env_error "doc-gap-resume.json 갱신 실패"; fi
      STAGE=review;;

    doc-gap)
      # 사용자 답 전에는 모델을 부르지 않는다. 답이 오면 검증자·디자이너 없이 워커 → 리뷰. 어느 substep 에서 죽어도 여기서 이어간다.
      gap_step="$(doc_gap_next_step)"; gap_unit="$(doc_gap_field '.unit_id')"; gap_review="$(doc_gap_field '.review')"
      gap_reason=UNDECIDED; [ "$(doc_gap_field '.origin')" != review ] || gap_reason=REVIEW_DOC_GAP
      # 수리된 단계(WORKER_PENDING/REVIEW_PENDING)라도 provenance 다섯 조건이 지금 깨져 있으면(답 삭제·frozen 문서 변경·밑바탕 PASS 무효) 모델 0회로 멈춘다
      if [ "$gap_step" != WAITING_USER ] && ! doc_gap_resolved_current; then
        stop_need_user DOC_GAP_SCOPE_EXCEEDED "사용자 해결 체크포인트($gap_step)의 provenance 가 현재 상태와 맞지 않는다 — 수리 뒤 계약 정본을 다시 고침(수리 시점에 고정한 지문과 불일치), 답 결정 없음, gap 해결 범위(현재 gap key 를 가진 DEC 의 추가·수정) 밖의 정본 변경, 원장 기존 줄 변경, 또는 밑바탕(impl consensus PASS 또는 impl 사용자 수리 USER_RESOLVED) 무효. 이미 고정된 체크포인트에는 새 승인 지문을 묵시적으로 발급하지 않는다 — 해당 변경을 수리 시점 상태로 되돌리고 재실행하거나, 새 구현 제안이면 사용자 확인 뒤 파일을 옮기지 말고 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --supersede-doc-gap $(contract_doc_gap_supersede_target) 로 이 체크포인트를 닫고(승인 플래그 .claude/ALLOW_CONTRACT_CHANGE 에 그 대상) 재실행(impl 재합의). 자동 복구 없음"
      fi
      # 범위 확장 요청은 사용자 답을 기다리는(WAITING_USER) unit 워커 gap 에만 받는다 — 이미 수리된 체크포인트 위의 요청을 조용히 무시하거나 적용하지 않는다(모델 0회)
      if [ "$gap_step" != WAITING_USER ] && [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then
        stop_need_user DOC_GAP_SCOPE_EXTENSION_INVALID "범위 확장 요청($DOC_GAP_SCOPE_EXT_FILE)이 있지만 DOC_GAP 체크포인트가 이미 수리됐다($gap_step — 지문 고정) — 확장은 사용자 답을 기다리는 unit 워커 gap 에서만 적용한다. 요청 파일을 치우고 재실행하거나, 파일을 더 넣어야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 적용 없음"
      fi
      case "$gap_step" in
        WAITING_USER)
          unanswered="$(doc_gap_unanswered)"
          if [ -n "$unanswered" ]; then
            log "사용자 결정 대기 중 — 답 없는 gap: $(printf '%s' "$unanswered" | paste -sd, -)"; doc_gap_report
            gap_guide="$(doc_gap_scope_extension_hint)"; [ -n "$gap_guide" ] || gap_guide=" $(decision_record_guide DOC_GAP)"
            stop_need_user "$gap_reason" "구현 중 발견된 미결정 사항 — 사용자 결정이 최종이며 검증자·디자이너를 다시 부르지 않는다. 각 gap 의 답을 --record-decision 으로 원장($ROOT/$DECISIONS_JOURNAL)에 기록하고(빈 답·플레이스홀더 불가) 그 결정을 담은 approach DEC 를 추가·수정해 resolved_gap_refs 에 그 gap key 를 넣은 초안(--contract-draft)으로 정본에 반영한 뒤 재실행. 답 없는 gap: $(printf '%s' "$unanswered" | paste -sd, -). 항목: $(doc_gap_open_detail "$unanswered").$gap_guide"
          fi
          doc_gap_approach_synced \
            || stop_need_user "$gap_reason" "모든 gap 에 답은 있지만 정본에 반영되지 않았다 — gap key($(doc_gap_field '[.gaps[].key] | join(", ")'))마다 그 key 를 resolved_gap_refs 에 가진 approach DEC 가 gap 기록 뒤 추가·수정돼야 한다($(_doc_gap_sync_json | jq -r '[.violations[] | select(.rule == "DOC_GAP_UNSYNCED") | .message] | join(" ; ")')). 사용자 결정을 DEC 에 반영한 초안을 수용(동기화)한 뒤 재실행. 러너·디자이너가 대신 쓰지 않는다"
          doc_gap_source_unchanged \
            || stop_need_user DOC_GAP_SOURCE_CHANGED "사용자 결정을 기다리는 동안 source worktree 가 DOC_GAP 발생 시점 tree($(doc_gap_field '.source_tree'))와 달라졌다 — 기존 리뷰·워커 결과를 조용히 재사용하지 않는다. 변경을 확인한 뒤 ① 그 tree 로 명시적으로 되돌리고 재실행하거나 ② 변경을 유지하려면 $(contract_doc_gap_keep_hint) 재실행(새 리뷰가 필요). 자동 원복 없음"
          # unit 워커 gap 의 범위 확장(요청 파일 또는 적용 중인 기록): 답·동기화·source tree 확인 뒤, 해결 범위 검사 전에 러너가 manifest 를 고친다(모델 0회).
          # 적용은 journal(APPLYING) → 네 manifest tmp+mv → APPLIED 이고, 중간에 죽으면 여기서 이어 간다. 요청이 없으면 아무것도 하지 않는다.
          if [ -n "$CHAIN_RECOVERY_PLAN" ] && [ -e "$DOC_GAP_SCOPE_EXT_FILE" ]; then
            if [ -L "$DOC_GAP_SCOPE_EXT_FILE" ] ||
                ! ext_targets="$(jq -ce '.unit_files' "$DOC_GAP_SCOPE_EXT_FILE")" ||
                ! chain_recovery_scope_targets_permitted "$ext_targets"; then
              stop_need_user DOC_GAP_SCOPE_EXTENSION_INVALID "이 복구에서 진행 중인 gap 또는 아직 시작하지 않은 뒤 unit만 범위를 넓힐 수 있습니다. 소스와 완료 기록은 그대로입니다."
            fi
            # The normal DOC_GAP guard below requires a separate exact user
            # answer with the approved path list; the recovery token isn't it.
          fi
          if doc_gap_scope_extension_apply; then
            log "DOC_GAP 범위 확장 적용됨($(doc_gap_field '.scope_extension.gap_tag')): $(doc_gap_field '[.scope_extension.unit_files | to_entries[] | "\(.key) +\(.value | join(","))"] | join(" ; ")') — manifest 원본·lock 갱신, impl 재합의 없음"
          else
            case $? in
              1) ;;
              2) stop_need_user DOC_GAP_SCOPE_EXTENSION_INVALID "범위 확장 요청을 적용할 수 없다(모델 호출 0회, manifest·체크포인트 단계는 그대로 WAITING_USER) — $DOC_GAP_EXT_DETAIL. 허용되는 것은 이 unit 워커 gap 의 unit(과 진행 흔적 없는 뒤 unit)의 scope 에 정확한 파일 경로를 더하는 것뿐이고, 그 목록은 사용자가 확인한 것으로 gap 의 답 USER_DECISION(질문 문구 그대로·실제 결정)의 scope_extension 과 같아야 한다. 요청($DOC_GAP_SCOPE_EXT_FILE)을 고치거나 답을 --record-decision 으로 다시 기록해(replaces 에 지금 답의 id) 재실행하거나, 범위·분할 자체를 바꿔야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 원복 없음. $(decision_record_guide DOC_GAP)";;
              3) stop_need_user DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE "범위에 더하려는 파일에 이 피처가 만들지 않은 변경이 있다(워커 기준선 → gap 시점, 모델 호출 0회, 확장 미적용) — $DOC_GAP_EXT_DETAIL. 누가 바꿨는지(다른 세션·사용자) 확인하기 전에는 이 피처의 범위로 가져오지 않는다. 변경의 소유자를 확인한 뒤 ① 그 변경을 정리(커밋·이동)하고 기준선과 같게 만든 뒤 재실행하거나 ② 그 파일을 요청에서 빼고 재실행. 자동 원복 없음";;
              *) env_error "DOC_GAP 범위 확장 기록·적용 실패${DOC_GAP_EXT_DETAIL:+ — $DOC_GAP_EXT_DETAIL} — doc-gap-resume.json 의 scope_extension 과 manifest 를 손으로 고치지 않는다(재실행하면 기록된 해시로 이어 간다)";;
            esac
          fi
          # 해결 범위 밖 변경(gap key 를 가진 DEC 가 아닌 정본 변경, 원장 기존 줄 변경)은 gap 해결이 아니라 새 제안 — 사용자 해결 경로로 우회하지 않는다.
          # 여기부터 확정(doc_gap_accept) 전까지는 체크포인트를 바꾸지 않는다: 어느 검사에서 멈추든 WAITING_USER 그대로라 사용자가 고친 뒤 같은 체크포인트로 재실행할 수 있다.
          if doc_gap_accept_precheck; then :; else
            case $? in
              2) stop_need_user DOC_GAP_SCOPE_EXCEEDED "gap 해결 범위(현재 gap key 를 가진 approach DEC 의 추가·수정 + 원장 append + 러너가 적용한 범위 확장) 밖의 정본 변경이 있다($(_doc_gap_sync_json | jq -r '[.violations[] | select(.rule == "DOC_GAP_SCOPE_EXCEEDED") | .message] | join(" ; ")') — 기준 스냅샷 $(doc_gap_field '.contract_base')) 또는 원장 기존 줄이 바뀌었다. 사용자 해결 경로로는 impl 재합의를 우회할 수 없다 — 의도한 새 구현 제안이면 사용자 확인 뒤 파일을 옮기지 말고 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --supersede-doc-gap $(contract_doc_gap_supersede_target) 로 닫고(승인 플래그 .claude/ALLOW_CONTRACT_CHANGE 에 그 대상) 재실행(impl 재합의), 아니면 정본을 gap 발생 시점으로 되돌리는 초안을 수용한 뒤 재실행.$(doc_gap_scope_extension_hint)";;
              *) env_error "doc-gap-resume.json 의 밑바탕(impl consensus PASS 또는 impl 사용자 수리 USER_RESOLVED)이 유효하지 않음 — 체크포인트·consensus-impl.json·user-escalation-resume-impl.json 을 손으로 고치지 않는다";;
            esac
          fi
          # 리뷰 gap(review-gap 워커 경로): 지문을 고정하기 **전에** 완료 unit 을 후보 상태로 검사한다(doc_gap_repair_preflight — 체크포인트는 읽기만).
          # gap 해결(DEC 반영)이 그 gap 과 연결되지 않은 unit 의 계약까지 바꿨으면 그 unit 의 완료는 유효하지 않고 review-gap 워커는 그 unit 을 다시 구현하지 않는다.
          # 먼저 고정하고 검사하면 안내대로 절을 되돌리거나 tag 를 보완해도 고정된 지문과 달라 재시도가 막힌다(feature 073) — 실패는 WAITING_USER 인 채 모델 0회로 돌려준다.
          gap_fp=""
          if [ -z "$gap_unit" ] && [ -n "$gap_review" ] && [ -f "$UNITS_MANIFEST_LOCK" ]; then
            if doc_gap_repair_preflight; then gap_fp="$DOC_GAP_PREFLIGHT_FP"; else
              case $? in
                2)
                  if [ "$DOC_GAP_PREFLIGHT_KIND" = DOC_GAP_LOCATION_UNRESOLVED ]; then
                    stop_need_user DOC_GAP_LOCATION_UNRESOLVED "이 체크포인트의 gap(현재 gap, 또는 gap 해결로 바뀐 DEC 가 가진 key 의 gap) 위치를 파일 경로로 확정할 수 없다 — 유효하지 않은 완료 unit 이 없어도 위치를 모르는 gap 의 해결은 승인하지 않는다. '무관한 unit 의 계약 변경'으로 단정하지 않고, 경로를 추정하거나 저장소를 검색하지도 않는다(모델 호출 0회, 체크포인트는 WAITING_USER 그대로 — 지문을 고정하지 않았다). $DOC_GAP_PREFLIGHT_DETAIL. ① 그 DEC 변경이 이 gap 의 해결이 아니면 DEC 를 gap 발생 시점으로 되돌리고 재실행 ② 위치가 확정된 다른 gap 의 해결이면 그 gap 의 key 를 resolved_gap_refs 에 넣고 재실행 — 둘 다 같은 체크포인트에서 다시 평가된다 ③ 위치를 확정할 수 없는 gap 의 해결로만 설명되는 DEC 이거나 유효하지 않은 unit 없이 현재 gap 의 위치만 미확정이면 러너가 연결을 정할 수 없다: $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 원복·자동 재합의 없음"
                  fi
                  stop_need_user DOC_GAP_SCOPE_EXCEEDED "DOC_GAP($(doc_gap_field '[.gaps[].key] | join(",")')) 해결 과정에서 그 gap 으로 설명되지 않는 완료 unit 의 계약 변경이 있다(모델 호출 0회, 체크포인트는 WAITING_USER 그대로 — 지문을 고정하지 않았다). $DOC_GAP_PREFLIGHT_DETAIL. 사용자 해결 예외는 ⓐ gap 의 경로가 scope 에 속한 unit 의 ⓑ 결정(DEC) 변경 가운데 ⓒ 그 DEC 의 resolved_gap_refs 에 gap key($(doc_gap_field '[.gaps[] | "[" + .key + "]"] | join(" / ")'))가 있는 것에만 적용된다. ① 의도하지 않은 변경이면 그 DEC 를 gap 발생 시점으로 되돌리고 재실행 ② gap 해결로 고친 DEC 인데 key 만 빠졌으면 resolved_gap_refs 에 해당 key 를 넣고 재실행 — 둘 다 같은 체크포인트에서 다시 평가된다(체크포인트를 치울 필요 없음) ③ gap 과 무관하게 의도한 변경이면 새 구현 제안이다: $(contract_doc_gap_keep_hint) 재실행(impl 재합의 → 그 unit 부터 변경 계약으로 다시 돈다). 자동 원복·자동 재실행 없음";;
                *) env_error "DOC_GAP 수리 사전 검사 실패(후보 상태 구성·unit 계약 진단) — 체크포인트는 바뀌지 않았다";;
              esac
            fi
          fi
          if doc_gap_accept "$gap_fp"; then :; else
            case $? in
              2) stop_need_user DOC_GAP_SCOPE_EXCEEDED "사전 검사 뒤 gap 해결 범위 밖의 정본·원장 변경이 생겼다 — 체크포인트는 WAITING_USER 그대로다. 되돌리고 재실행";;
              3) stop_need_user DOC_GAP_SCOPE_EXCEEDED "사전 검사와 확정 사이에 impl 입력(정본·원장)이 바뀌었다 — 검사하지 않은 문서의 지문을 고정하지 않는다(체크포인트는 WAITING_USER 그대로). 편집을 마친 뒤 재실행";;
              *) env_error "doc-gap-resume.json 수리 기록 실패 — 체크포인트·consensus-impl.json·user-escalation-resume-impl.json 을 손으로 고치지 않는다";;
            esac
          fi
          if [ -n "$CHAIN_RECOVERY_PLAN" ]; then
            chain_recovery_gap_accept_binding || {
              chain_recovery_stop_verdict "" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME" "$CONTRACT_FILE"
              stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인된 DOC_GAP 수리 근거가 현재 복구와 다릅니다."
            }
          fi
          log "DOC_GAP 사용자 결정 확인 ($(doc_gap_field '[.gaps[].key] | join(",")')) — DEC 동기화·source tree 불변 — 검증자·디자이너 없이 워커로"
          continue;;
        WORKER_PENDING)
          if [ -n "$gap_unit" ]; then
            # unit 워커 DOC_GAP: 그 unit 은 완료 처리되지 않았으므로 일반 worker stage 가 첫 미완료 unit(= 그 unit)부터 직렬로 이어간다
            log "unit $gap_unit 부터 워커 재개(앞선 완료 unit 은 건너뜀)"; STAGE=worker; continue
          fi
          if [ -z "$gap_review" ]; then
            # verify 의 worker-fix 가 낸 미결정: 결정이 정본 DEC 에 반영됐으므로 verify 로 돌아가 테스트 → 필요하면 worker-fix 가 다시 돈다
            # 빠른 검사가 설정돼 있으면 review 로 간다 — 이 미결정은 리뷰 전 빠른 검사 수정(worker-check-fix)이 낸 것일 수 있고(아직 승인이 없다),
            # verify 의 worker-fix 가 낸 것이어도 수정된 코드는 검사 → 리뷰를 다시 지나야 한다. 미설정이면 종전대로 verify(승인 지문이 stale 이면 거기서 review 로).
            doc_gap_set_step RESOLVED || env_error "doc-gap-resume.json 갱신 실패"
            if fast_check_configured; then STAGE=review; else STAGE=verify; fi
            continue
          fi
          # gap 해결(DEC 반영)이 그 gap 과 연결되지 않은 unit 의 계약까지 바꿨으면 그 unit 의 완료는 더 이상 유효하지 않다(unit_contract_drift_covered) —
          # review-gap 워커는 그 unit 을 다시 구현하지 않으므로 워커·리뷰어를 부르기 전에 모델 0회로 멈춘다.
          # 새로 수리되는 체크포인트는 WAITING_USER 의 사전 검사를 통과해야만 여기 온다. 이 검사는 이미 WORKER_PENDING 으로 고정된 체크포인트(이 수정 이전에 고정된 것,
          # 고정 뒤 unit 산출물이 바뀐 것)를 같은 기준으로 다시 본다 — 지문은 이미 고정돼 있으므로 여기서 문서를 고치는 복구는 없다(묵시적으로 새 지문을 발급하지 않는다).
          if [ -f "$UNITS_MANIFEST_LOCK" ]; then
            gap_diag="$(doc_gap_units_diagnosis)" || env_error "완료 unit 진단 실패"
            if doc_gap_diagnosis_classify "$gap_diag"; then :; else
              [ "$?" -eq 2 ] || env_error "완료 unit 진단 분류 실패"
              stop_need_user "$DOC_GAP_PREFLIGHT_KIND" "이미 수리된(WORKER_PENDING — 지문 고정) DOC_GAP 체크포인트($(doc_gap_field '[.gaps[].key] | join(",")'))에서 gap 으로 설명되지 않는 완료 unit 이 있다(모델 호출 0회). $DOC_GAP_PREFLIGHT_DETAIL. 사용자 해결 예외는 ⓐ gap 의 경로가 scope 에 속한 unit 의 ⓑ 결정(DEC) 변경 가운데 ⓒ 그 DEC 의 resolved_gap_refs 에 gap key($(doc_gap_field '[.gaps[] | "[" + .key + "]"] | join(" / ")'))가 있는 것에만 적용된다. 이 체크포인트의 지문은 수리 시점 문서에 고정돼 있다 — 문서를 더 고치면 고정된 지문과 달라져 provenance 불일치로 멈춘다(새 지문을 묵시적으로 발급하지 않는다). ① unit 산출물(units/<id>/)이 수리 뒤 바뀌었으면 원 상태로 되돌리고 재실행 ② 문서를 고쳐야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의 → 그 unit 부터 변경 계약으로 다시 돈다). 자동 원복·자동 재실행 없음"
            fi
          fi
          # 리뷰 DOC_GAP: review-gap 워커 1회. 재시작 안전성 — 이 gap 의 워커가 이미 끝났다고 **증명될 때만** 재호출 없이 리뷰로 간다.
          # 증명 = 체크포인트의 worker_run(DONE) 이 지금의 실행 식별자(리뷰 내용·미결정 ID·사용자 결정·계약)와 같고, 호출 전 tree == source tree,
          # 현재 tree == 기록된 after tree, 결과 파일이 기록 당시 내용의 유효한 DONE 이다. review-gap-*.tree / review-gap-result.json 만으로는 판정하지 않는다 —
          # 그 파일들은 앞 gap 의 워커가 남긴 것일 수 있고, 그 워커가 코드를 바꾸지 않았으면 tree 가 전부 같다(feature 061: Gap A 직후 Gap B 의 워커를 건너뜀).
          # source tree 가 기록과 다르면(외부 변경) fail closed, 완료 여부가 불확실하면 자동 재호출 없이 멈춘다. 모델 호출 없이 판정.
          cur_tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패"
          gap_identity="$(doc_gap_worker_identity)" || env_error "review-gap 워커 실행 식별자 계산 실패"
          gap_why="$(doc_gap_worker_run_verdict "$gap_identity" "$cur_tree")" && gap_verdict=0 || gap_verdict=$?
          case "$gap_verdict" in
            0) ;;
            10)
              log "review-gap 워커 결과 재사용 — 같은 실행 식별자(${gap_identity:0:12}…)의 DONE 기록·결과 파일·after tree 가 현재와 일치 — 재호출 없이 리뷰로"
              doc_gap_set_step REVIEW_PENDING "$cur_tree" || env_error "doc-gap-resume.json 갱신 실패"; STAGE=review; continue;;
            11) stop_need_user DOC_GAP_SOURCE_CHANGED "review-gap 워커 단계의 source worktree 가 기록된 tree($gap_why)와 다르다(현재 $cur_tree) — 조용히 진행하지 않는다. 그 tree 로 되돌리고 재실행하거나, 변경을 유지하려면 $(contract_doc_gap_keep_hint) 새 리뷰. 자동 원복 없음";;
            12) stop_need_user WORKER_OUTCOME_UNCERTAIN "review-gap 워커($(basename "$gap_review"))의 기존 결과를 이 gap 의 완료로 확정할 수 없다 — $gap_why. 같은 워커를 자동 재호출하지 않고 결과도 재사용하지 않는다(모델 호출 0회, 체크포인트를 손으로 고치지 않는다). 작업 트리와 $WORK_DIR/review-gap-result.json 을 확인한 뒤, 그 호출을 버리고 새 리뷰부터 다시 하려면 $(contract_doc_gap_keep_hint) 재실행(impl 지문이 stale 이면 impl 재합의를 거친다). 자동 원복 없음";;
            *) env_error "review-gap 워커 실행 기록 판정 실패 (verdict $gap_verdict)";;
          esac
          # 후속 경계 세션 교체 판단: 세션 전제 확인 뒤, 이 gap 의 워커 실행 기록을 남기기 전(결속 근거 = 체크포인트의 source tree)
          ensure_feature_worker_session
          worker_rotation_followup_boundary review-gap
          # 호출 직전에 식별자와 호출 전 tree 를 체크포인트에 남긴다 — 이 뒤에 남는 결과 파일은 이 식별자의 것으로만 해석된다
          doc_gap_worker_run_start "$gap_identity" "$cur_tree" "$WORK_DIR/review-gap-result.json" || env_error "doc-gap-resume.json 갱신 실패(review-gap 워커 시작 기록)"
          write_state doc-gap RUNNING "" "review-gap worker ($(basename "$gap_review"))"
          log "=== review-gap 워커: DOC_GAP 사용자 결정 + 같은 리뷰의 FIX_CODE 를 함께 구현 ($(basename "$gap_review")) ==="
          RUN_TAG=review-gap REVIEW_FILE="$gap_review" DOC_GAP_REVIEW="$gap_review" \
            GAP_CONTEXT="$(printf 'Review JSON: %s\nDiff at review time: %s\n\nUndecided items and user decisions:\n%s' "$gap_review" "$(dirname "$gap_review")/diff-round-$(printf '%02d' "$(doc_gap_field '.round')").patch" "$(doc_gap_prompt_block)")" \
            NATIVE_WORKER_SITE=review-gap run_worker worker-review-gap.md
          # run_worker 가 돌아왔다 = 모든 게이트·세션 수용을 지난 유효한 DONE 이다(UNDECIDED 는 새 체크포인트를 쓰고 거기서 멈춘다).
          # 결과 파일 해시·after tree 를 식별자와 함께 고정한 뒤에 단계를 넘긴다 — 두 기록 사이에서 죽어도 다음 실행이 위 판정으로 재사용한다.
          doc_gap_worker_run_done "$(cat "$WORK_DIR/review-gap-after.tree")" || env_error "doc-gap-resume.json 갱신 실패(review-gap 워커 완료 기록)"
          doc_gap_set_step REVIEW_PENDING "$(cat "$WORK_DIR/review-gap-after.tree")" || env_error "doc-gap-resume.json 갱신 실패"
          STAGE=review; continue;;
        REVIEW_PENDING)
          # 단계가 넘어갔다고 증명을 생략하지 않는다 — 완료 기록(worker_run DONE)·식별자·결과 파일 해시를 다시 확인하고, 리뷰가 아직 진행되지 않았으면 tree 도 본다.
          # (WORKER_PENDING 의 재사용 판정만 검사하면, 완료 기록 뒤 결과 파일·리뷰·결정이 바뀌어도 재개가 그대로 리뷰로 들어간다.) 모델 호출 없이 판정.
          cur_tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패"
          gap_identity="$(doc_gap_worker_identity)" || env_error "review-gap 워커 실행 식별자 계산 실패"
          gap_why="$(doc_gap_review_entry_verdict "$gap_identity" "$cur_tree")" && gap_verdict=0 || gap_verdict=$?
          case "$gap_verdict" in
            0) ;;
            11) stop_need_user DOC_GAP_SOURCE_CHANGED "review-gap 워커 완료 뒤 리뷰가 시작되기 전에 source worktree 가 기록된 after tree($gap_why)와 달라졌다(현재 $cur_tree) — 워커 결과를 그 위의 리뷰로 조용히 잇지 않는다. 그 tree 로 되돌리고 재실행하거나, 변경을 유지하려면 $(contract_doc_gap_keep_hint) 새 리뷰. 자동 원복 없음";;
            12) stop_need_user WORKER_OUTCOME_UNCERTAIN "리뷰 대기(REVIEW_PENDING) 중인 review-gap 워커($(basename "$gap_review"))의 완료를 확정할 수 없다 — $gap_why. 리뷰로 진행하지 않고 워커도 자동 재호출하지 않는다(모델 호출 0회, 체크포인트를 손으로 고치지 않는다). 작업 트리와 $WORK_DIR/review-gap-result.json 을 확인한 뒤, 그 호출을 버리고 새 리뷰부터 다시 하려면 $(contract_doc_gap_keep_hint) 재실행(impl 지문이 stale 이면 impl 재합의를 거친다). 자동 원복 없음";;
            *) env_error "review-gap 워커 완료 기록 판정 실패 (verdict $gap_verdict)";;
          esac
          STAGE=review; continue;;
        *) STAGE=worker; continue;;
      esac;;

    review)
      # 리뷰어를 부르기 전에 완료 unit 의 정적 검사 증거가 지금의 코드에 대한 것인지 확인한다(모델 0회 — 아니면 그 unit 의 검사만 재실행, 위반이면 사용자에게).
      unit_checks_refresh "review 진입"
      # --new-review-attempt 는 이 실행의 첫 리뷰 루프 호출에만 전달한다(verify 실패 뒤의 재리뷰까지 새 시도로 만들지 않는다)
      set +e; FEATURE_RELEASE_VERIFIED_BY="$$" FEATURE_REVIEW_NEW_ATTEMPT="$NEW_REVIEW_ATTEMPT" bash "$SKILL_DIR/scripts/impl-review-loop.sh"; rc=$?; set -e
      NEW_REVIEW_ATTEMPT=0
      native_propagate_rc "$rc"
      case $rc in
        0)
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_set_step RESOLVED || env_error "doc-gap-resume.json 갱신 실패"
          STAGE=verify;;
        2)
          # 리뷰 루프가 수정자까지 돌린 뒤 사용자에게 돌아온다(리뷰 체크포인트는 초기화됨) — tree 가 review-gap 워커의 after tree 와 달라진 것은 정상이므로 진행 사실을 남긴다
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          case "$(jq -r '.status' "$WORK_DIR/state.json")" in
            # 교착·한도는 합의 단계 에스컬레이션이 아니다 — 리뷰 루프가 남긴 review-escalation-resume.json 에 --review-resolution 으로 답한다
            DEADLOCK|MAX_ROUNDS_EXCEEDED|REVIEW_ESCALATION) stop_need_user REVIEW_ESCALATION "$(review_escalation_detail)";;
            REVIEW_RESOLUTION_STALE) stop_need_user REVIEW_RESOLUTION_STALE "수용한 리뷰 결정의 전제가 새 attempt 연결 전에 바뀌었다: $(review_escalation_drift | paste -sd, -) — 되돌리고 재실행하거나 --new-review-attempt. 모델 0회";;
            REVIEW_CONTRACT_CHANGE_PENDING) stop_need_user REVIEW_CONTRACT_CHANGE_PENDING "CONTRACT_CHANGE 로 답했지만 계약 입력이 그대로다 — 기존 계약 변경 절차로 바꾼 뒤 재실행. 모델 0회";;
            REVIEW_ESCALATION_CORRUPT) stop_need_user REVIEW_ESCALATION_CORRUPT "$(review_escalation_corrupt_detail)";;
            REVIEW_RESOLUTION_TAMPERED) stop_need_user REVIEW_RESOLUTION_TAMPERED "리뷰 결정 기록(원장·대기 기록·attempt 연결)이 맞지 않는다 — $WORK_DIR/live.log 의 [STOP] 사유를 보고 호출 전 상태로 되돌린 뒤 재실행. 자동 복구 없음";;
            *) stop_need_user "$(jq -r '.status' "$WORK_DIR/state.json")" "구현 리뷰 중단 — state.json.review 의 남은 이슈를 사용자에게 보고";;
          esac;;
        3)
          # 리뷰어 DOC_GAP: 사용자 결정. 루프가 doc-gap-resume.json(WAITING_USER, 리뷰·source tree 포함)을 남겼다 — impl 재합의 없음.
          log "리뷰어 DOC_GAP — 사용자 결정 필요:"; doc_gap_report
          stop_need_user REVIEW_DOC_GAP "리뷰어가 구현 중 미결정 solution shape 를 보고함($(jq -r '.issues' "$WORK_DIR/state.json")) — 사용자 결정이 최종이며 검증자·디자이너·impl 재합의 없이 review-gap 워커 1회(DOC_GAP 결정 + 같은 리뷰의 FIX_CODE $(jq -r '[.issues[] | select(.action=="FIX_CODE") | .id] | join(",")' "$(jq -r '.review' "$WORK_DIR/state.json")")) → 리뷰로 간다. 각 issue 의 답을 --record-decision 으로 원장($ROOT/$DECISIONS_JOURNAL)에 기록하고 그 결정을 담은 approach DEC(resolved_gap_refs 에 그 gap key)를 초안으로 정본에 반영한 뒤 재실행(gap key 는 항목에 표기된 값 그대로 — 보통 issue id, 앞선 gap 과 겹치면 @N 이 붙는다). 항목: $(doc_gap_field '[.gaps[] | "[\(.key)] \(.question) (options: \(.options|join(" | ")); refs: \(.refs|join(", ")); impact: \(.impact))"] | join(" ; ")'). $(decision_record_guide DOC_GAP)";;
        4)
          # 리뷰어 출력 계약 위반: 승인도 수정 요청도 아니다. 루프가 원본·진단·입력 지문을 reviews/invalid-review.json 에 남겼고 재실행은 리뷰어 0회다.
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          stop_need_user REVIEW_OUTPUT_INVALID "리뷰어 출력이 계약에 어긋나 수용하지 않음(attempt $(jq -r '.attempt' "$WORK_DIR/state.json") round $(jq -r '.round' "$WORK_DIR/state.json"), invocation $(jq -r '.invocation_id' "$WORK_DIR/state.json")) — $(jq -r '.why' "$WORK_DIR/state.json"). 위반: $(jq -r '[.errors[] | "[\(.rule_id)] issue=\(if .issue_id=="" then "-" else .issue_id end) field=\(.field) observed=\(.observed)"] | join(" ; ")' "$WORK_DIR/state.json"). 같은 프롬프트를 같은 세션에 재전송하지 않는다 — 그대로 재실행하면 모델 호출 0회로 같은 진단이 나온다. 복구: ① 검사기 버그였으면 고친 뒤 재실행(저장된 출력을 로컬 재검증) ② 새 리뷰가 필요하면 '--new-review-attempt' 를 붙여 재실행(새 attempt Round 1, 새 세션 — 이전 미수용 세션·resume marker 는 건드리지 않는다). 기록: $WORK_DIR/reviews/invalid-review.json, 원본: $(jq -r '.review' "$WORK_DIR/state.json")";;
        5)
          # 프로젝트 빠른 검사 규칙 위반: 리뷰어는 호출되지 않았다(리뷰 체크포인트 그대로). 리뷰 JSON 이 없으므로 수정자(입력 계약 = 리뷰 JSON)를 쓰지 않고,
          # verify 실패와 같은 형태로 기존 워커 수정 1회(진단 로그 = TEST_LOG) → review 재진입 → 루프가 검사부터 다시 → 통과한 코드만 리뷰어로 간다.
          # 한도는 MAX_TEST_RETRIES 를 재사용하되 verify 재시도와 따로, 피처 전체에 누적해 센다(통과해도 되돌리지 않는다 — 수정자가 위반을 반복해 만드는 순환을 끊는다). 끝난 수정 턴만 센다.
          # 범위 밖 수정·index 변경·기준선 변조·미결정(UNDECIDED → 사용자)·결과 불확실은 run_worker 의 기존 게이트가 그대로 처리한다.
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          fc_log="$(jq -r '.log' "$WORK_DIR/state.json")"; fc_record="$(jq -r '.record' "$WORK_DIR/state.json")"
          [ "$FAST_CHECK_RETRIES" -lt "$MAX_TEST_RETRIES" ] \
            || stop_need_user FAST_CHECK_RETRIES_EXHAUSTED "프로젝트 빠른 검사($(fast_check_cmd))의 규칙 위반이 자동 수정 한도(MAX_TEST_RETRIES=$MAX_TEST_RETRIES, 피처 누적 — 이미 ${FAST_CHECK_RETRIES}회 사용) 뒤에도 남아 있다 — 리뷰어를 부르지 않았고 추가 자동 수정도 하지 않는다. 진단 원본: $fc_log (기록: $fc_record, 이전 실행: $WORK_DIR/fast-check/history.jsonl). 복구: 진단이 가리키는 위반을 feature-scope 범위 안에서 직접 고치거나, 규칙·검사 명령 쪽이 틀렸으면 프로젝트의 검사 설정을 고친 뒤 같은 명령으로 재실행 — 검사부터 다시 돌고 통과해야 리뷰로 간다. 규칙이 합의 문서·conventions 와 충돌하면 어느 쪽이 맞는지 사용자가 정한다. 체크포인트·run-state·지문을 지우거나 고쳐서 넘기지 않는다"
          fc_tag="check-fix-$(printf '%02d' "$((FAST_CHECK_RETRIES + 1))")"
          write_state review RUNNING "" "$fc_tag ($((FAST_CHECK_RETRIES + 1))/$MAX_TEST_RETRIES)"
          log "빠른 검사 규칙 위반 → 워커 수정 $((FAST_CHECK_RETRIES + 1))/$MAX_TEST_RETRIES (진단 $fc_log) → 재검사"
          # 후속 경계 세션 교체 판단: 이번 턴의 진행 기록·이전 기록 이동 전(결속 근거에 닫힌 이전 check-fix 기록이 들어간다)
          ensure_feature_worker_session
          worker_rotation_followup_boundary check-fix
          # 같은 tag 의 이전 시도(사용자 결정으로 끝난 UNDECIDED 턴 등)가 남긴 tree 기록을 이번 시도의 것으로 오인하지 않게 옮겨 둔다(삭제하지 않는다)
          fc_stamp="$(date '+%Y%m%d-%H%M%S')"
          for fc_old in "$WORK_DIR/$fc_tag-before.tree" "$WORK_DIR/$fc_tag-after.tree" "$WORK_DIR/$fc_tag-merge-base.json"; do
            [ ! -f "$fc_old" ] || mv "$fc_old" "$fc_old.prev-$fc_stamp" || env_error "이전 수정 턴 기록 보존 실패: $fc_old"
          done
          # 호출 직전에 진행 기록을 남긴다 — 이 뒤 어디서 멈추든(러너 강제 종료 포함) 다음 실행이 check_fix_pending_resolve 로 이 턴의 완료·범위를 먼저 판정한다
          # 확정을 멱등하게 만드는 두 입력을 함께 남긴다: 호출 전 한도 값(retries_before)과 호출 전 worker-result.json 사본(병합의 왼쪽)
          cp "$WORKER_RESULT" "$WORK_DIR/$fc_tag-merge-base.json.tmp" && mv "$WORK_DIR/$fc_tag-merge-base.json.tmp" "$WORK_DIR/$fc_tag-merge-base.json" \
            || env_error "호출 전 worker-result.json 사본 기록 실패: $WORK_DIR/$fc_tag-merge-base.json"
          jq -n --arg tag "$fc_tag" --arg log "$fc_log" --arg now "$(date '+%FT%T%z')" --argjson retries_before "$FAST_CHECK_RETRIES" \
            '{version:1, active:true, tag:$tag, check_log:$log, retries_before:$retries_before, started_at:$now}' > "$CHECK_FIX_PENDING.tmp" \
            && mv "$CHECK_FIX_PENDING.tmp" "$CHECK_FIX_PENDING" || env_error "check-fix.pending.json 기록 실패"
          TEST_LOG="$fc_log" RUN_TAG="$fc_tag" NATIVE_WORKER_SITE=check-fix run_worker worker-check-fix.md
          check_fix_turn_accept "$fc_tag"
          STAGE=review; continue;;   # 수정된 코드는 검사부터 다시 — 수정 전 승인·리뷰는 지문이 달라져 재사용되지 않는다
        6)
          # 프로젝트 빠른 검사 실행 오류: 통과도 위반도 아니다. 코드 수정으로 풀 수 없으므로 워커·수정자를 부르지 않고 사용자에게 돌려보낸다(재실행 = 검사부터).
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          stop_need_user FAST_CHECK_ERROR "프로젝트 빠른 검사($(fast_check_cmd))를 끝까지 실행하지 못했다 — $(jq -r '.kind' "$WORK_DIR/state.json"): $(jq -r '.detail' "$WORK_DIR/state.json"). 통과·생략·규칙 위반 어느 것으로도 처리하지 않았고 리뷰어·수정자·워커를 부르지 않았다(자동 코드 수정 없음). 로그: $(jq -r '.log' "$WORK_DIR/state.json"), 기록: $(jq -r '.record' "$WORK_DIR/state.json"). 복구(kind 별): COMMAND_NOT_RUNNABLE = 도구 설치·경로·실행 권한 확인 / TIMEOUT = 검사 범위를 줄이거나(FAST_CHECK_CHANGED_FILES) config.sh 의 FAST_CHECK_TIMEOUT_SEC 조정 / UNEXPECTED_EXIT·NO_DIAGNOSTICS = 명령이 0(정상)·1(위반 + 진단 출력)·그 외(오류) 계약을 따르도록 프로젝트 어댑터를 고친다 / INVALID_CONFIG = FAST_CHECK_TIMEOUT_SEC 를 양의 정수로 / WORKTREE_MODIFIED = 검사가 파일을 바꿨다: 기록의 modified_paths 를 확인해 되돌릴지 유지할지 사용자가 정하고(자동 원복 없음) 명령에서 자동 수정·포매팅을 뺀다 / INDEX_MODIFIED = 검사가 git index 를 바꿨다: index 를 검사 전 상태로 직접 되돌린다(자동 복구 없음) — 되돌리기 전의 재실행은 검사 명령을 실행하지 않고 다시 멈춘다. 고친 뒤 같은 명령으로 재실행하면 검사부터 다시 돈다. FAST_CHECK_CMD 를 비워 검사를 끄는 것은 사용자가 명시적으로 정할 때만"
          ;;
        7)
          # 수정자가 완료 unit 의 검사 대상 코드를 바꿨다: 리뷰 루프가 다음 리뷰어를 부르기 전에 돌려보냈다(체크포인트 = 다음 라운드 REVIEWER_PENDING).
          # review 재진입의 unit_checks_refresh 가 그 unit 의 검사만 다시 돌린다(모델 0회) — 통과하면 같은 attempt 의 리뷰어부터, 위반이면 UNIT_CHECK_STALE_VIOLATION.
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          log "수정자 변경 뒤 Unit 정적 검사 증거가 낡음(unit $(jq -r '.unit' "$WORK_DIR/state.json"): $(jq -r '.why' "$WORK_DIR/state.json")) → 리뷰어 호출 전에 검사만 재실행"
          STAGE=review; continue;;
        *) env_error "impl-review-loop 실패 (exit $rc)";;
      esac;;

    verify)
      require_units_contract_current verify
      if ! verify_approved_fingerprint; then
        STALE_COUNT=$((STALE_COUNT + 1))
        [ "$STALE_COUNT" -ge 2 ] && stop_need_user APPROVAL_STALE_REPEATED "승인 후 작업 트리가 반복 변경됨 — 외부 변경 원인 확인 필요"
        log "승인 지문 불일치 → 재리뷰"; STAGE=review; continue
      fi
      STALE_COUNT=0
      # 승인된 코드가 완료 unit 의 정적 검사 증거와 같은 코드인지 확인한다 — 리뷰 루프 안에서 수정자가 이미 검사한 코드를 고쳤으면 그 unit 의 검사만 다시 돌린다(모델 0회).
      unit_checks_refresh "verify 진입"
      # ---------- 위험도별 추가 검증(선택 — RISK_VERIFY_CMD, 엔진은 scripts/fast-check.sh 의 risk_verify_run) ----------
      # 리뷰 승인(승인 지문 유효) 뒤, 전체 TEST_CMD 앞에서 프로젝트 명령 하나가 변경의 위험도를 판정하고 필요한 추가 검증을 직접 수행한다. 하네스는 위험도 규칙을 모른다.
      # 성공 캐시는 없다 — verify 에 들어올 때마다(수정 뒤 재승인, 재개 포함) 지금의 승인된 코드로 다시 실행한다. 새 모델 호출·새 수정 루프도 없다:
      #   PASS / SKIPPED(미설정) → 종전대로 TEST_CMD
      #   VIOLATION → TEST_CMD 실패와 같은 경로·같은 한도(MAX_TEST_RETRIES, test_retries 공유): 기존 worker-fix 1회 → review(재승인 필수) → verify(재검증)
      #   ERROR(도구 누락·타임아웃·읽기 전용 위반·결과 JSON 없음/형식 오류) → 자동 수정 없이 사용자(RISK_VERIFY_ERROR)
      #   NEEDS_USER(위험도 UNKNOWN / needs_human) → 자동 수정·모델 추측 없이 사용자(RISK_VERIFY_NEEDS_USER)
      rv_rc=0; risk_verify_run "verify (승인 $(cat "$WORK_DIR/approved.fingerprint" | cut -c1-12))" || rv_rc=$?
      case "$rv_rc" in
        0) log "위험도별 추가 검증 통과 — risk_level $(jq -r '.risk_level' "$CHECK_RECORD"), 실행한 검증 $(jq -c '[.checks[]? | "\(.name // "?")=\(.status // "?")"]' "$CHECK_RECORD")";;
        10) ;;
        20)
          rv_level="$(jq -r '.risk_level // "UNKNOWN"' "$CHECK_RECORD")"
          log "위험도별 추가 검증 실패(규칙·검증 위반, risk_level $rv_level) — $CHECK_LOG"
          [ "$TEST_RETRIES" -ge "$MAX_TEST_RETRIES" ] && stop_need_user RISK_VERIFY_RETRIES_EXHAUSTED "위험도별 추가 검증(${RISK_VERIFY_CMD:-})의 위반이 자동 수정 한도(MAX_TEST_RETRIES=$MAX_TEST_RETRIES, 최종 테스트 수정과 공유 — 이미 ${TEST_RETRIES}회 사용) 뒤에도 남아 있다(risk_level $rv_level) — TEST_CMD 를 실행하지 않았고 DONE 이 아니다. 진단 원본: $CHECK_LOG (기록: $CHECK_RECORD, 이전 실행: $WORK_DIR/risk-verify/history.jsonl). 복구: 진단이 가리키는 문제를 feature-scope 범위 안에서 직접 고치거나(고친 코드는 재리뷰·재검증을 지난다) 검증 명령 쪽이 틀렸으면 프로젝트 설정을 고친 뒤 같은 명령으로 재실행. 체크포인트·run-state·지문을 지우거나 고쳐서 넘기지 않는다"
          # 기존 worker-fix 프롬프트(세션 계약 지문에 포함 — 바꾸지 않는다)의 ${TEST_LOG} 로 진단 묶음을 넘긴다. 수정 뒤 기존 승인은 무효 → 재리뷰 → verify 재진입 시 재검증.
          rv_diag="${CHECK_LOG%.log}.diag.log"
          {
            echo "[RISK VERIFY DIAGNOSTICS] Diagnostic bundle built by the runner. After review approval, the project risk-based extra verification (${RISK_VERIFY_CMD:-}) reported violations (risk_level $rv_level; the full test has not run yet)."
            echo "Fix rules: fix only the problems the diagnostics point at, in code. Do not edit the verification command · verification script · rule/config files, or make the verification skip, to pass or avoid it. However, a rule/config file change that the agreed documents (implementation · approach sections) explicitly require and that is inside the feature-scope.json scope is normal implementation (implement it as is). If the agreed contract and a verification rule conflict, do not decide at will; report UNDECIDED. If the fix requires a product policy or design decision, do not decide at will; report UNDECIDED."
            echo "Verifications run: $(jq -c '.checks // []' "$CHECK_RECORD")"
            echo "Raw verification output: $CHECK_LOG"
            ! check_plan_enabled || echo "Check plan (which checks run when · declared rule paths): $WORK_DIR/check-plan.json — look at it only when needed."
            echo
            check_digest_section "$CHECK_LOG" "$([ ! -f "$(check_digest_path "$CHECK_LOG")" ] || check_digest_path "$CHECK_LOG")" || :
          } > "$rv_diag.tmp" && mv "$rv_diag.tmp" "$rv_diag" || env_error "위험도별 검증 진단 묶음 기록 실패: $rv_diag"
          ensure_feature_worker_session
          worker_rotation_followup_boundary verify-fix
          TEST_RETRIES=$((TEST_RETRIES + 1))
          write_state verify RUNNING "" "worker-fix $TEST_RETRIES/$MAX_TEST_RETRIES (risk-verify)"
          TEST_LOG="$rv_diag" WORKER_CALL_REASON=verify_fix_risk NATIVE_WORKER_SITE=verify-fix run_worker worker-fix.md
          STAGE=review; continue;;   # 워커 수정 후 기존 승인은 무효 → 재리뷰 필수 → 승인되면 verify 가 검증부터 다시 한다
        30) stop_need_user RISK_VERIFY_ERROR "위험도별 추가 검증(${RISK_VERIFY_CMD:-})을 끝까지 실행하지 못했다 — $CHECK_KIND: $CHECK_DETAIL. 통과·생략·위반 어느 것으로도 처리하지 않았고 워커·리뷰어를 부르지 않았으며 TEST_CMD 도 실행하지 않았다(DONE 아님, 자동 코드 수정 없음). 로그: $CHECK_LOG, 기록: $CHECK_RECORD. 복구(kind 별): RESULT_INVALID = 명령이 exit 0 일 때 \$RISK_VERIFY_RESULT 에 {\"risk_level\":\"LOW|MEDIUM|HIGH|CRITICAL|UNKNOWN\", \"checks\":[{\"name\":…,\"status\":\"PASS|FAIL|SKIPPED\"}]} 를 쓰도록 프로젝트 어댑터를 고친다(결과가 없으면 위험도를 LOW 로 가정하지 않는다) / RESULT_INCONSISTENT = exit 0 인데 checks 에 FAIL 이 있다: 실패한 검증이 있으면 명령이 exit 1 + 진단을 내도록 어댑터를 고친다(코드 위반으로 처리하지 않았다 — 워커 수정 없음) / COMMAND_NOT_RUNNABLE = 도구 설치·경로·실행 권한 / TIMEOUT = RISK_VERIFY_TIMEOUT_SEC 조정 또는 검증 범위 축소 / UNEXPECTED_EXIT·NO_DIAGNOSTICS = 0(정상)·1(위반 + 진단 출력)·그 외(오류) 계약 / INVALID_CONFIG = RISK_VERIFY_TIMEOUT_SEC 를 양의 정수로 / WORKTREE_MODIFIED = 검증이 소스를 바꿨다: 기록의 modified_paths 를 확인해 되돌릴지 사용자가 정하고(자동 원복 없음 — 범위 안 변경이 남으면 승인 지문이 달라져 재리뷰를 지난다) 명령이 작업 트리 밖(임시 디렉터리)에서 산출물을 만들게 고친다 / INDEX_MODIFIED = 검증이 git index 를 바꿨다: index 를 검증 전 상태로 직접 되돌린다(자동 복구 없음) — 되돌리기 전의 재실행은 검증 명령·모델 호출 0회로 다시 멈춘다. 고친 뒤 같은 명령으로 재실행하면 검증부터 다시 돈다. RISK_VERIFY_CMD 를 비워 검증을 끄는 것은 사용자가 명시적으로 정할 때만";;
        40) stop_need_user RISK_VERIFY_NEEDS_USER "위험도별 추가 검증(${RISK_VERIFY_CMD:-})이 자동으로 통과시킬 수 없는 결과를 냈다 — $CHECK_KIND: $CHECK_DETAIL. 위험도를 LOW 로 가정하지 않았고 모델에게 판정·수정을 맡기지 않았으며 TEST_CMD 도 실행하지 않았다(DONE 아님). 판정 근거: $(jq -c '.reasons // []' "$CHECK_RECORD"), 실행한 검증: $(jq -c '.checks // []' "$CHECK_RECORD"), 로그: $CHECK_LOG, 기록: $CHECK_RECORD. 사용자에게 보고하고 결정을 받는다: RISK_UNKNOWN = 이 변경을 분류할 규칙을 프로젝트의 검증 명령에 추가한다 / HUMAN_REVIEW_REQUIRED = 프로젝트가 정한 확인 절차(검증 명령이 요구하는 승인 조건)를 사용자가 수행한다. 그 뒤 같은 명령으로 재실행하면 검증부터 다시 돈다. 사용자 지시 없이 RISK_VERIFY_CMD 를 비우거나 결과를 고쳐서 넘기지 않는다";;
        *) env_error "위험도별 추가 검증 헬퍼 실패(스냅샷·기록 불가, rc $rv_rc) — 검증 결과를 알 수 없으므로 진행하지 않는다";;
      esac
      # 로그 경로는 실행마다 고유해야 한다 — 같은 초에 verify 가 두 번 돌면(빠른 실패 → 수정 → 재승인) 초 단위 이름이 겹쳐,
      # append-only 기록(verify.history.jsonl)의 앞 행이 가리키는 로그를 덮어쓴다. 겹치면 -2, -3 … 을 붙인다(기존 이름 형식은 그대로).
      verify_stamp="$(date '+%Y%m%d-%H%M%S')"; verify_dup=1
      test_log="$WORK_DIR/reviews/verify-$verify_stamp.log"
      while [ -e "$test_log" ]; do verify_dup=$((verify_dup + 1)); test_log="$WORK_DIR/reviews/verify-$verify_stamp-$verify_dup.log"; done
      verify_limit="${VERIFY_TIMEOUT_SEC:-3600}"
      # 기준선 고지(baseline-notice.json)를 이 실행 앞에서 정하고 한 줄로 남긴다. 검증하는 tree 와 ignored 입력 digest(적용할 기준선이 있을 때만)는 명령보다 먼저 찍는다 — 귀속의 입력 신원이다
      verify_status_file="${test_log%.log}.status"; verify_digest=""; verify_owned=false; verify_attr='[]'
      : > "$verify_status_file" || env_error "최종 검증 명령별 종료 코드 기록 파일 생성 실패: $verify_status_file"
      baseline_notice_write || env_error "기준선 고지($BASELINE_NOTICE) 기록 실패"
      log "$(baseline_notice_line)"
      verify_tree="$(snapshot_worktree_tree)" || env_error "최종 검증 전 작업 트리 스냅샷 실패"
      if jq -e '.applicable' "$BASELINE_NOTICE" >/dev/null; then
        mkdir -p "$WORK_DIR/baseline-check" || env_error "기준선 작업 디렉터리 생성 실패"
        verify_digest="$(baseline_ignored_digest)" || verify_digest=""
      fi
      log "전체 테스트: $TEST_CMD (TEST_CMD+LINT_CMD 합산 제한 ${verify_limit}s)"
      verify_t0=$SECONDS
      # TEST_CMD 와 그 성공 뒤 LINT_CMD 를 한 번의 한도 실행(자기 프로세스 그룹)으로 감싼다 — 두 명령 문자열은 위치 인자로 넘겨 다시 인용하지 않는다.
      # 감싸는 셸은 TERM 을 미뤄(trap :) 안쪽 명령이 정리를 마치고 끝날 때까지 그룹 리더로 남는다(유예 동안 기다린다). 시작한 명령의 종료 코드는 로그 옆 .status 에 남는다
      set +e
      bounded_group_run verify "$verify_limit" 10 "${test_log%.log}.timeout" "$test_log" "$PWD" \
        env "${BASELINE_ENV_UNSET_ARGS[@]}" "FEATURE_TEST_RUN=runner:$test_log" bash -c 'trap : TERM; echo "start test" >> "$3"; bash -o pipefail -c "$1"; rc=$?; echo "exit test $rc" >> "$3"; [ "$rc" = 0 ] || exit "$rc"
          echo "[$(date "+%F %T")] [feature-run] 린트: $2"; echo "start lint" >> "$3"; bash -o pipefail -c "$2"; rc=$?; echo "exit lint $rc" >> "$3"; exit "$rc"' verify "$TEST_CMD" "$LINT_CMD" "$verify_status_file"
      set -e
      test_outcome_classify "$test_log"; rc="$BOUNDED_EXIT_CODE"
      ! baseline_role_trees_reach "$verify_tree" || verify_owned=true
      if [ "$TEST_OUTCOME" = FAIL ]; then
        verify_attr="$(baseline_attribution "$verify_status_file" "$verify_owned" "$verify_digest")" || env_error "최종 검증 실패의 기준선 귀속 계산 실패"
      fi
      # 실행 기록(append-only 증거 — 재개 판정에 쓰지 않는다): DONE 뒤 분석이 최종 검증 실패·재시도 횟수를 센다
      jq -nc --argjson rc "$rc" --arg log "$test_log" --argjson d "$((SECONDS - verify_t0))" --arg now "$(date '+%FT%T%z')" \
        --arg st "$TEST_OUTCOME" --argjson lim "$verify_limit" --arg cause "$TEST_OUTCOME_CAUSE" --arg gc "$BOUNDED_GROUP_CLEANUP" \
        --arg tree "$verify_tree" --argjson owned "$verify_owned" --slurpfile notice "$BASELINE_NOTICE" --argjson attr "$verify_attr" \
        '{status:$st, exit_code:$rc, log:$log, duration_sec:$d, at:$now, timeout_sec:$lim, cause:(if $cause=="" then null else $cause end), group_cleanup:$gc,
          tree:$tree, ownership_established:$owned, baseline:$notice[0], attribution:$attr}' >> "$WORK_DIR/reviews/verify.history.jsonl" \
        || env_error "최종 검증 실행 기록 저장 실패"
      # 시간 초과·불명 종료는 코드 위반이 아니다 — 워커·리뷰어를 부르지 않고 수정 한도도 쓰지 않은 채 사용자에게 돌려준다(review 로 돌아가지 않는다)
      verify_stop_detail="최종 verify — 로그 $test_log, 한도 ${verify_limit}s(TEST_CMD+LINT_CMD 합산), 원인 $TEST_OUTCOME_CAUSE, exit $rc, 그룹 정리 $BOUNDED_GROUP_CLEANUP. 워커·리뷰어 호출 없음, 수정 한도 차감 없음(test_retries=$TEST_RETRIES). 멈춘 원인을 확인한 뒤 같은 명령으로 재실행하면 승인 지문이 유효할 때 모델 재호출 없이 verify 부터 다시 돈다(한도는 VERIFY_TIMEOUT_SEC)"
      [ "$BOUNDED_GROUP_CLEANUP" != left ] || verify_stop_detail="$verify_stop_detail. 테스트 프로세스 그룹이 정리 뒤에도 남아 있다 — 직접 확인하라"
      verify_stop_detail="$verify_stop_detail. 마지막 출력(같은 실행의 다른 실패가 있을 수 있다): $(test_log_tail "$test_log")"
      case "$TEST_OUTCOME" in
        TIMEOUT) stop_need_user VERIFY_TIMEOUT "$verify_stop_detail";;
        INCONCLUSIVE) stop_need_user VERIFY_INCONCLUSIVE "$verify_stop_detail";;
      esac
      if [ $rc -ne 0 ]; then
        log "테스트/린트 실패 (exit $rc) — $test_log"; tail -30 "$test_log"
        # 명령별 귀속은 진단이다 — 아래 재시도 한도·다음 단계는 귀속과 무관하게 종전대로다
        verify_attr_lines="$(jq -r '.[].line' <<< "$verify_attr")"
        while IFS= read -r verify_attr_line; do [ -z "$verify_attr_line" ] || log "$verify_attr_line"; done <<< "$verify_attr_lines"
        [ "$TEST_RETRIES" -ge "$MAX_TEST_RETRIES" ] && stop_need_user TEST_RETRIES_EXHAUSTED "테스트 실패 $((TEST_RETRIES + 1))회 — $test_log. 명령별 귀속(진단 — 결과를 바꾸지 않는다): $(paste -sd' ' - <<< "$verify_attr_lines")"
        # 후속 경계 세션 교체 판단: TEST/LINT 가 작업 트리를 바꿀 수 있으므로 승인 지문을 이 자리에서 다시 확인한다(worker_rotation_followup_boundary)
        ensure_feature_worker_session
        worker_rotation_followup_boundary verify-fix
        TEST_RETRIES=$((TEST_RETRIES + 1))
        write_state verify RUNNING "" "worker-fix $TEST_RETRIES/$MAX_TEST_RETRIES"
        # 진단 묶음은 실행 기록이 있으면 늘 만든다(귀속 줄을 싣는다). 출력 요약(판정 아님)은 실패 위치 줄이 있을 때만 요약 절로, 아니면 원본 출력 절로 싣는다. verify.history.jsonl 의 log 는 원본 그대로
        verify_fix_log="${test_log%.log}.diag.log"; CHECK_DIGEST=""
        jq -nc --argjson rc "$rc" '{status:"FAIL", kind:"final-test", exit_code:$rc, timed_out:false}' > "$test_log.record.json" \
          && check_digest_write "$test_log" "$test_log.record.json" final-test \
          || log "[WARN] 최종 테스트·린트 출력 요약을 만들지 못했다 — 원본 출력으로 진행: $test_log"
        { echo "[VERIFY DIAGNOSTICS] Diagnostic bundle built by the runner. After review approval, the full test and lint failed (TEST_CMD then LINT_CMD, same log)."
          echo "Run: TEST_CMD=$TEST_CMD / LINT_CMD=$LINT_CMD = FAIL (exit $rc) — raw output: $test_log"
          echo "Baseline attribution per failing command (runner diagnostics from recorded statuses and identities only — not a verdict; the fix must still make TEST_CMD and LINT_CMD pass):"
          printf '%s\n' "$verify_attr_lines"
          ! check_plan_enabled || echo "Check plan (which checks run when · declared rule paths): $WORK_DIR/check-plan.json — look at it only when needed."
          echo
          check_digest_section "$test_log" "$CHECK_DIGEST" || :
        } > "$verify_fix_log.tmp" && mv "$verify_fix_log.tmp" "$verify_fix_log" || env_error "최종 검증 진단 묶음 기록 실패: $verify_fix_log"
        TEST_LOG="$verify_fix_log" WORKER_CALL_REASON=verify_fix_test NATIVE_WORKER_SITE=verify-fix run_worker worker-fix.md
        STAGE=review; continue   # 워커 수정 후 기존 승인은 무효 → 재리뷰 필수
      fi
      log "테스트·린트 통과"
      if ! verify_approved_fingerprint; then
        STALE_COUNT=$((STALE_COUNT + 1))
        [ "$STALE_COUNT" -ge 2 ] && stop_need_user APPROVAL_STALE_REPEATED "테스트·린트가 작업 트리를 반복 변경 — 스냅샷/자동 포맷 확인 필요"
        log "테스트·린트가 작업 트리를 바꿈 → 재리뷰"; STAGE=review; continue
      fi
      STAGE=done;;

    done)
      require_units_contract_current DONE
      write_state done DONE "" "Phase 3 승인 + 전체 테스트 통과. 커밋은 사용자 지시 시에만."
      notify_feature_done || true   # DONE 기록 성공 뒤에만, 피처당 1회 — 실패해도 exit 0 그대로
      anomaly_n="$(cli_anomaly_count)"
      [ "$anomaly_n" -eq 0 ] || log "[WARN] CLI 종료코드 불일치 복구 $anomaly_n 건 — $CLI_ANOMALY_LOG (raw exit code 는 usage.jsonl 에 그대로)"
      # [Added] 완료 보고: usage_summary 의 같은 숫자로 Claude 보고 비용 + 추정 비용(codex·claude native — API 표준 요금 환산) + 추정 불가 건수를 모두 적는다.
      # reported+estimated 는 실제 청구액이 아니다. interactive 오케스트레이터 자체 비용은 usage.jsonl 범위 밖이라 섞지 않는다. (중단 경로도 같은 함수)
      report_terminal_usage   # DONE 기록 뒤의 수집·회고·비용 출력(모델 호출 0회, 실패해도 DONE 유지)
      log "DONE"
      skill_reference_hint DONE ""
      feature_result_block 0 DONE "" ""
      exit 0;;

    *) env_error "알 수 없는 stage: $STAGE";;
  esac
done
