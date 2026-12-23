# 사슬 복구 코드 지도

진입점은 종전의 `../chain-recovery.sh`다. 호출자는 이 파일만 source 한다.
아래 파일은 같은 `chain_recovery_*` 함수 공간을 나눈 것이며 독립 라이브러리가 아니다.
모듈화 자체는 기존 함수 이름·인자·반환 코드·기록 형식을 유지한다. 필요한 책임부터 읽고, 호출한 함수의
정의가 필요할 때만 다음 파일로 이동한다. 표의 함수 이름에는 `chain_recovery_`를 붙인다.

| 파일 | 책임 · 먼저 볼 함수 |
| --- | --- |
| `evidence.sh` | 계약 입력·완료 근거·ignored 파일 고정: `contract_binding`, `done_evidence`, `ignored_paths` |
| `plan.sh` | 최초·후속 계획, 열린 작업의 보류, 해제된 세대의 의무: `plan`, `build_plan`, `replan_hold`, `open_obligations` |
| `generation.sh` | Git pack 봉인과 활성화·후속 세대 교체 저널: `seal`, `read_active`, `activate`, `supersede_resume`, `inputs_current` |
| `doc-gap.sh` | 질문 발행·증인·승인·연속 답변 결속: `gap_publish_prepare`, `gap_publish_finish`, `gap_accept_binding`, `worker_gap_current` |
| `receipt.sh` | PASS 기록 형식·발행·무결성·현재 검사 근거: `write_receipt`, `receipt_integrity`, `receipt_legacy`, `receipt_check_current` |
| `verdict.sh` | 재사용/정지 판정·문구 변경 승인·완료 수용: `decide`, `stop_at`, `try_text_approval`, `unit_admissible` |
| `attempts.sh` | 워커 시도·답변 이력의 수용과 퇴역: `attempt_absent`, `attempt_phase`, `accept_worker`, `answer_history`, `retire_attempt` |
| `late.sh` | 뒤늦은 실패의 추가 수리 예산·권한·재개: `dispatch_permitted`, `authorize_late`, `late_dispatch_current`, `start_late` |
| `lineage.sh` | 봉인된 변경 계보와 결과 제거/재사용 증명: `lineage_proven`, `result_removed`, `reuse_candidate`, `later_changes_block` |
| `revalidate.sh` | 결정적 검사·실패 관측·최종 마감·진행 복구: `revalidate`, `finish_units`, `source_permitted`, `catch_up` |
| `discard.sh` | after-tree 없이 버려진 요청의 종료 증명: `discarded_request`, `wip_evidence`, `retire_discarded_worker` |
| `status.sh` | 실행과 같은 가드를 쓰는 읽기 전용 조회: `replan_preview`, `status` |
| `cancel.sh` | 취소된 세대의 재개 결속과 중단 검사 보관: `cancel_resume_id`, `resume_cancelled`, `cancel_if_requested` |

## 흐름을 따라 읽기

- 계획/승인: `plan` → `evidence`·`discard` → `generation`.
- unit 재사용: `verdict` → `revalidate` → `lineage`. 검사 증거는 `receipt`, 결정은 `verdict`에 기록된다.
- 워커 재실행: `attempts`; 질문이 생기면 `doc-gap`, 최종 검사 뒤 수리면 `late`.
- 조회 불일치: `status`부터 읽고 그 분기가 부르는 실행 가드로 이동한다.

진입점은 모듈을 모두 읽은 뒤 반환한다. 모듈끼리 source 하거나 읽었다는 전역 플래그를
두지 않는다. 반복 source도 종전처럼 정의를 다시 읽는다. 로드 시 기존 두 JQ 상수
(`CHAIN_RECOVERY_RECEIPT_JQ`, `CHAIN_RECOVERY_IN_SCOPE_JQ`)만 대입하며 복구 동작은
호출 전까지 실행하지 않는다. 모듈 경로는 진입점의 옆에서 찾으므로 현재 디렉터리나
공용 런타임의 `current`를 따라가지 않는다. 따라서 피처에 결속된 버전의 코드만 읽는다.

## 과거 기록 호환

v1 PASS와 `lineage_version`이 없는 과거 v2는 기존 증거를 그대로 보존한다.
과거 v2의 `lineage_progress_tree`·`lineage_done_tree_sha256`이 있으면 기존 일곱 필드
계보 해시를 검증하고, 없던 실행 ID 결속은 새로 만들어 내지 않는다. 이미 마감된 세대의
역사 증거로는 유효하지만, 활성 복구의 현재 PASS로 승격하려면 기존 결정적 검사를 한 번
받는다. 새 PASS가 생긴 뒤 동일한 재개에서는 다시 검사하지 않는다.

새 v2는 `lineage_version: 2`로 구분하며, 기존 계보와 `lineage_sha256`을 제외한 정렬된
전체 기록을 함께 결속한다. 실제 예약 ID·계약 지문·tree·입력·로그·판정은 예약 해제
후에도 대조된다. 새 형식의 해시 오류는 과거 형식으로 낮춰 수용하지 않는다.
일반 완료·late·최종 마감·다음 워커 전·취소·의무 마감은 같은 `receipt_integrity`를 쓴다.
현재 PASS는 현재 unit 계약과도 대조하되, 역사 마감은 이후 승인된 계약 변경을 이유로
정상 기록을 손상으로 판정하지 않는다. 전체 계약 결속 값 역시 기록 당시 값으로 보존하며
현재 전역 계약과 같아야 한다는 새 조건은 두지 않는다.
해제 의무와 마감 목록은 승인된 계획 및 해당 세대의 검사 근거에 결속하며, 폐기한
실행 요청은 이동된 before-tree에서도 요청 ID별 한 번만 호출 예산에 포함한다.

모든 버전의 저장된 ignored 입력 목록은 정규화한 해시와 먼저 대조한다. 해시만 현재 입력과
같아도 목록이 다르면 통과하지 않는다. 승인 기록과 해제 의무 중 한쪽만 남거나 끊어진
링크가 있어도 같은 의무 판독기를 거쳐 확인되지 않은 완료를 재사용하지 않는다.
