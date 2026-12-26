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
# 대화형 Claude 부모만 짧은 정상 경로를 쓴다. 다른 CLI·역할 실행과 명시적인 축약 해제는 원문을 받는다.
feature_parent_view() {
  [ "${FEATURE_TOOL_OUTPUT_COMPACT:-1}" != 0 ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] &&
    [ -n "${CLAUDE_PID:-}" ] && [ -z "${FEATURE_ROLE_CHILD:-}" ]
}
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
    if feature_parent_view; then
      case "$1:${2:-}:$name" in
        NATIVE_AGENT_REQUIRED::native-agent.md)
          if [ "${3:-0}" = 2 ]; then marker="반복 절차 (exit 42"; fi;;
        NEED_DOCS:DESIGN_MISSING:phase0-design.md) marker="설계 시작 절차";;
        NEED_DOCS:IMPL_DOCS_MISSING:phase0-design.md) marker="구현 전 근거 확인";;
        NEED_DOCS:IMPL_DOCS_MISSING:impl-docs.md) marker="구현 시작 절차";;
        DONE:*:done-finalize.md|FINALIZE:FINALIZED:done-finalize.md) marker="승인 후 정상 반영";;
      esac
    fi
    item="$SKILL_DIR/references/$name"
    if [ -n "$marker" ] && range="$(skill_reference_section "$item" "$marker")"; then
      IFS=$'\t' read -r from to head <<< "$range"
      item="$item:L$from-L$to ($head; Read offset=$from limit=$((to - from + 1)))"
      ranged=" — 표시된 절 전체를 읽고 추가 절은 해당 조건일 때만 읽는다"
    fi
    items="$items${items:+ , }$item"
  done
  lead="다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시)"
  [ "$1:${3:-0}" != NATIVE_AGENT_REQUIRED:2 ] || ranged=""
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

# 인자 해석과 단독 명령(scripts/run-entry.sh)
[ -f "$SKILL_DIR/scripts/run-entry.sh" ] || { echo "[FAIL] 스크립트 없음: run-entry.sh (인자 해석과 단독 명령) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)" >&2; exit 1; }
source "$SKILL_DIR/scripts/run-entry.sh"

# 러너 단일 실행 락(scripts/run-control.sh)
[ -f "$SKILL_DIR/scripts/run-control.sh" ] || { echo "[FAIL] 스크립트 없음: run-control.sh (러너 단일 실행 락) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)" >&2; exit 1; }
source "$SKILL_DIR/scripts/run-control.sh"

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
# 기준선 기록의 신원·고지·귀속과 기준선 사전 검사(scripts/baseline-check.sh)
[ -f "$SKILL_DIR/scripts/baseline-check.sh" ] || env_error "스크립트 없음: baseline-check.sh (기준선 기록의 신원·고지·귀속과 기준선 사전 검사) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/baseline-check.sh"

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

# 계약 영향 미리 보기(scripts/run-gates.sh)
[ -f "$SKILL_DIR/scripts/run-gates.sh" ] || env_error "스크립트 없음: run-gates.sh (계약 영향 미리 보기) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/run-gates.sh"

# DONE 이후 승인 지문 확인과 재승인(scripts/reapprove.sh)
[ -f "$SKILL_DIR/scripts/reapprove.sh" ] || env_error "스크립트 없음: reapprove.sh (DONE 이후 승인 지문 확인과 재승인) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/reapprove.sh"

# 재개 지점 결정(scripts/run-resume.sh)
[ -f "$SKILL_DIR/scripts/run-resume.sh" ] || env_error "스크립트 없음: run-resume.sh (재개 지점 결정) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/run-resume.sh"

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


if [ "${BASELINE_CHECK:-1}" != 0 ] && [ ! -f "$WORK_DIR/worker-baseline.tree" ]; then
  case "$STAGE" in
    design|impl) baseline_tree="$(snapshot_worktree_tree)" || env_error "기준선 사전 검사 전 작업 트리 스냅샷 실패"
                 baseline_check_run EARLY "$baseline_tree";;
  esac
fi
# 상태 기계(scripts/run-stages.sh)
[ -f "$SKILL_DIR/scripts/run-stages.sh" ] || env_error "스크립트 없음: run-stages.sh (상태 기계) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/run-stages.sh"
