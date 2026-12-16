# feature_007 리뷰 반영(2·3·4차) — 진행 상황 (커밋 대상 아님)

정본 작업 위치: `.claude/worktrees/intelligent-tharp-65863c` (main 7814bdb 위 미커밋). `compassionate-wilbur-038d46` 은 2차 리뷰 전 사본이다.

## 끝난 것
- 2차 리뷰 P1 6건·P2 4건, AC-10 편집 도구 가드(reviews/ 는 디자이너 candidate 때문에 제외, run-state.json 포함).
- 디자이너 candidate 게이트(goal 4.1): 워커 진입 뒤 candidate 가 지금 유효한 완료 unit·진행 중 워커 계약·lock 을 새로 무효화하면 수용하지 않고
  계약 초안으로 옮겨 DESIGNER_CANDIDATE_APPROVAL_REQUIRED 로 멈춘다(contract-change.sh contract_change_candidate_effect, consensus-loop.sh 수용 직전).
  disposition 줄은 판정에 쓰지 않는다(원장 형식이 아니라 지문 입력이 깨졌던 버그를 고침).
- smoke-contract-change 34절 통과(D4·D5 포함). 게이트를 끈 변이에서 D4 실패 확인. R3·R6·D3 변이 확인, R1·K2·R2·D3 수정 전 실패 확인.
- smoke-cli-exit-mismatch H: 앞 사례의 워커 잔여물을 reset_tree 로 치우게 고쳐 통과.
- Wip_복구 에 인터페이스 변경 알림 → 충돌 없음 확인, 그쪽은 이 커밋 위로 rebase 하며 --recover 를 같은 가드 규칙에 넣는다.

## 3차 리뷰 반영 (2026-12-15)
- P1-1 대기 gap 위 승인 → 계획에 SUPERSEDE_DOC_GAP 조치, 적용(finish)이 체크포인트를 닫는다(W2·H-3).
- P1-2 SUPERSEDED 뒤 새 gap 기록이 lock 에 들어간 적용 확장을 승계(_doc_gap_ext_carry_locked, S10b).
- P1-3 lock 보관 뒤에도 units_manifest_file(projection 원본)로 unit 판정, 목록이 비면 판정 불가(D6).
- P1-4 훅 능력 표식 + status 불일치 + init 이 배포본 그대로인 이전 훅만 갱신(smoke-project-init I7, I4 기대값).
- P2-1 write_state 가 재개 지점 전 기록에서 누적 횟수·stage 를 잇는다(P21, smoke-doc-gap H-1 단언 원복).
- P2-2 DEFER 보존·draft_rejected(P22). 안내 문구(hold·supersede 대상), 훅 경로 정규화(G9).
- 새 재현 절은 수정 전 사본에서 실패 확인(H-3 은 W2 와 같은 경로로 대신). 전체 스모크 63/63. 4차 리뷰용 패치(25파일) 전달.
- Wip_복구 에 SUPERSEDE_DOC_GAP 조치·훅 표식 알림은 그 세션이 연결되지 않아 못 보냈다 — 다시 연결되면 알린다.

## 4차 리뷰 반영 (2026-12-15)
- P1-1 승인된 lock 재확정의 manifest 지문 연결(applied/<id>/manifests-rebase.json before→after, 워커 진입이 after 를 채움). 확장 사슬 검사는 그 기록을 따라 도달 가능하면 잇는다(연달아 여러 번 재확정 포함), carry 는 같은 unit scope 귀속까지 확인(S10c: 두 번 재확정 → 확장 답 → DONE, 대조군 셋).
- P1-2 init 갱신 분기에 _project_inside, 밖 훅은 알리기만(I7).
- P2-1 DOC_GAP_SOURCE_CHANGED 3곳 안내를 대상이 붙은 --supersede-doc-gap 으로(S10d — impl 재합의 → unit 03 → 리뷰 → DONE).
- P2-2 보관 결과에 초안·기준 sha·원장 끝 줄 복원 명령(절대 경로)(H1b).
- P2-3 능력 표식 훅의 없음·실행 권한 없음을 status 불일치로, 링크·밖 훅은 init 이 하지 않는다고 안내(I7, 변이 넷 확인).
- 바뀐 기존 기대값: I4 픽스처 pre_bash_guard.sh chmod 755, I7 guard_cmd 를 bash 없이 직접 실행.
- 러너 pipefail 버그 하나를 스스로 냈다 고침(_doc_gap_manifest_rebases).
- Wip_복구 에 알릴 것(세션 없음): 계획 조치 SUPERSEDE_DOC_GAP{target,step,keys}, txn.json doc_gap_target, applied/<id>/manifests-rebase.json, 훅 능력 표식 줄.

## 사용자 결정 (2026-12-15)
- AC-04: 지금 정책 유지 — 워커 진입 전(구현 합의만 끝난) 재합의는 보호하지 않는다. 완료 작업이 없어 정상 합의 루프다. 3차 리뷰 답변에 이 근거를 적는다.
- 커밋: 5차 리뷰 결과를 받은 뒤, 통과하면 한다(지금은 하지 않는다). 5차 리뷰용 패치 sha256 292be33c… 전달, 전체 스모크 63/63.

## 남은 일
- AC-11·12·13 부분(실제 신호·두 세션 동시·preflight timeout 미검증), AC-16 은 Wip_복구 몫.
- 문서: exit-states-resume.md 에 DESIGNER_CANDIDATE_APPROVAL_REQUIRED 절 추가함. SKILL.md 는 손대지 않음.
- 미추적 specs/feature_007/report/(1차 보고서)와 이 파일은 커밋에서 뺀다.
