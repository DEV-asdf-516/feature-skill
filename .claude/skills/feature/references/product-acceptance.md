# 제품 수동 인수와 코드 검증

`DONE`은 구현 리뷰와 자동 검사가 끝났다는 뜻이다. `AC.mode=MANUAL`은 **검증 방식**이며 구현을 생략하거나 워커가 임의로 범위를 미룰 수 있다는 뜻이 아니다.

종료 보고서 `outcome.product_acceptance`는 기존 `review_status`, `verification_status`, `user_acceptance`와 독립이다. 기존 `user_acceptance=NOT_APPLICABLE`은 리뷰 미승인 예외 수용이 불필요하다는 뜻이지, 제품을 사용자가 검수했다는 뜻이 아니다.

| 상태 | 의미 |
|---|---|
| PENDING | MANUAL AC가 있지만 실제 관측이나 명시적 보류 근거를 아직 제출하지 않음 |
| PASS | 모든 MANUAL AC에 대해 정확한 후보의 수동 관측 기록과 증거 파일을 제출함 |
| DEFERRED | 하나 이상을 사용자가 명시적으로 보류함. `accepted=false`; 합격으로 보고하지 않음 |
| NOT_REQUIRED | 현재 정본에 MANUAL AC가 없음. 사용자가 제품을 승인했다는 뜻은 아님 |
| LEGACY_UNVERIFIED | 정본 계약이 없는 구버전 산출물. 제품 인수 사실을 추정하지 않음 |
| INVALID | 보고서에서 계약을 확인할 수 없음. finalize는 오류를 숨기지 않고 거부함 |

## 제출

MANUAL AC가 있으면 `--finalize` 또는 실제 `--apply-unapproved`는 아래 receipt를 요구한다. 보류 중에도 코드 DONE과 기존 복구 체크포인트는 유지한다. `--apply-unapproved --plan`은 수동 인수 미완료를 표시하며 읽기 전용 계획을 볼 수 있다.

```sh
bash .claude/skills/feature/scripts/feature-run.sh --feature <id> --finalize \
  --product-acceptance <receipt.json>
```

기본 finalize가 멈출 때 현재 `feature_id`, 전체 feature snapshot `tree`, 정본 파일 바이트의 `contract_sha256`, 미확인 AC 목록을 출력한다. 관측 또는 명시적 보류를 얻은 후보의 값만 사용한다. 새 코드나 계약으로 바뀌었다고 해시만 새로 붙여 과거 증거를 재사용하지 않는다. 코드 재승인은 종전 `--reapprove`, 계약 변경은 기존 재계획 절차를 따른다.

아래는 AC-001을 관측하고 AC-002를 보류한 형식 예시다. `<...>`는 실제 값을 채울 자리이지 유효한 증거가 아니다. 순수 PASS에는 `decisions:[]`를 넣는다.

```json
{
  "version": 1,
  "feature_id": "feature_002",
  "tree": "<관측한 feature tree>",
  "contract_sha256": "<정본 SHA-256>",
  "results": [
    {
      "id": "AC-001",
      "status": "PASS",
      "observed_by": "OPERATOR",
      "summary": "대상 앱에서 실제 입력과 시선 반응을 관측했다",
      "evidence": {
        "path": ".agent-work/product-evidence/observation.md",
        "sha256": "<증거 파일 SHA-256>"
      }
    },
    {"id": "AC-002", "status": "DEFERRED", "decision_ref": "UD-001"}
  ],
  "decisions": [
    {
      "type": "USER_DECISION",
      "id": "UD-001",
      "scope": "impl",
      "question": "<AC-002 수동 인수를 보류할지 물은 실제 질문>",
      "answer": "<보류를 허용한 사용자 답 원문>",
      "source": {"kind": "USER_MESSAGE", "reference": "<원본 메시지 식별자 또는 위치>"},
      "recorded_at": "<결정 기록 시각>",
      "product_acceptance": {
        "status": "DEFERRED",
        "tree": "<같은 feature tree>",
        "contract_sha256": "<같은 정본 SHA-256>",
        "acceptance_refs": ["AC-002"]
      }
    }
  ]
}
```

- `results`는 현재 정본의 MANUAL AC를 정확히 한 번씩 포함한다. AUTOMATED AC, 누락, 중복, 추가 ID는 거부한다.
- PASS는 `observed_by=USER|OPERATOR`, 실제 관측 설명, 읽을 수 있는 증거 파일과 SHA-256이 필요하다. 파일은 피처 worktree의 `.agent-work/product-evidence/`에 둔다. 빈 파일, 상대 경로 탈출이나 symlink 경로는 허용하지 않는다. 증거와 계약은 archive에서 다시 해시를 대조한다.
- DEFERRED는 receipt 안의 한 USER_DECISION을 `decision_ref`로 가리킨다. `source.kind`는 `USER_MESSAGE|ASK_USER_QUESTION`이고 원문 위치와 명시적 AC 범위가 필요하다. 같은 답 한 번으로 여러 AC를 보류할 수 있다. 이미 명시적으로 보류를 허용한 결정은 다시 묻지 말고 그 원문과 출처를 보존한다. 일반적인 “finalize해 줘”를 제품 검수 보류로 해석하지 않는다.
- receipt의 결정은 제품 인수 증거이며 구현 계약 `decisions.jsonl`에 덧붙이지 않는다. 따라서 수동 확인 보류 때문에 이미 끝난 구현 unit을 다시 실행하지 않는다. 구현 범위를 줄이거나 기능 자체를 연기하려면 이 receipt가 아니라 계약 변경 승인이 필요하다.
- 이 검사는 기록의 형식, 결속과 파일 동일성을 검사한다. 관측 내용의 진실성이나 사용자 미감 승인을 자동 판정하는 장치는 아니다. 자동 테스트 로그를 수동 관측으로 바꿔 적지 않는다. 사용자의 평가가 필요한 AC는 실제 사용자 답을 증거에 보존한다.
- 종료 보고서는 finalize 전 상태다. 실제 반영 시 인수 결과와 원문 결정은 archive `finalize.json.product_acceptance`에 보존하며 `acceptance`(기존 리뷰 예외 수용)는 그대로 분리한다. 보류는 반영을 허용해도 제품 합격은 아니다. 다른 원본 변경과 합친 merge tree의 제품 동작을 이 feature tree의 관측으로 검증했다고 보고하지 않는다.
- 이미 FINALIZED인 옛 archive는 다시 검수하거나 내용을 고쳐 쓰지 않는다. 정본을 사용하던 피처의 정본이 유실된 경우에는 구버전으로 위장하지 않고 거부한다.
