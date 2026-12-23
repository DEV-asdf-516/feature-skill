# 선택 검사 설정

프로젝트 빠른 검사, Unit 정적 검사, 위험도별 추가 검증, 프로젝트 계약 preflight, 검사 계획 전달의 설정 방법과 예시다. 실행 계약의 원문은 [pipeline-contracts.md](../.claude/skills/feature/references/pipeline-contracts.md)다.

## 프로젝트 빠른 검사 (선택)

프로젝트가 빠른 컨벤션 검사 명령을 갖고 있으면 LLM 구현 리뷰어를 부르기 전에 그 명령을 먼저 돌려, 명백한 위반에 리뷰 호출을 쓰지 않게 할 수 있다. 스킬은 명령을 연결하고 결과를 구분할 뿐이다. 어떤 도구로 무엇을 검사할지는 프로젝트가 정하고 검사 스크립트도 프로젝트가 작성한다(특정 언어, 도구, 규칙 파일 형식을 요구하지 않는다). 전체 계약은 `references/pipeline-contracts.md` 의 "프로젝트 빠른 검사".

**설정**: 프로젝트의 `.claude/feature/config.sh`(이관 전의 프로젝트 사본이면 `.claude/skills/feature/config.sh`). 설정하지 않으면(빈 값이거나 줄이 없는 기존 config.sh) 종전 흐름 그대로이고 로그에 `[fast-check] 생략(…): FAST_CHECK_CMD 미설정` 만 남는다.

```bash
FAST_CHECK_CMD="scripts/convention-check.sh"   # 피처 worktree 루트에서 bash -o pipefail -c 로 실행된다
FAST_CHECK_TIMEOUT_SEC=120                      # 제한 시간(초). 넘으면 실행 오류
```

**명령 계약**

| 항목 | 내용 |
|---|---|
| 실행 위치 | 피처 worktree 루트(원본 저장소가 아니다). 검사 스크립트는 저장소에 커밋돼 있어야 worktree 에 존재한다 |
| 셸 | 명령 문자열은 `bash -o pipefail -c` 로 돈다. 파이프 앞 단계의 실패는 뒤쪽 필터(`tail`·`head`)가 성공해도 그 종료 코드로 남는다 |
| 종료 코드 | `0` 정상 / `1` 규칙 위반 / 그 외·타임아웃 = 실행 오류 |
| 진단 | 위반이면 규칙, 파일, 위치, 내용을 stdout/stderr 로(형식 자유, 워커가 원본을 그대로 읽는다). exit 1 인데 출력이 없으면 실행 오류 |
| 읽기 전용 | 자동 수정, 포매팅, 파일 생성/삭제·`git add` 금지. 실행 전후 작업 트리와 git index 를 비교해 달라졌으면 실행 오류(변경은 원복하지 않고 보존) |
| 환경 변수 | `FAST_CHECK_ROOT`(worktree 루트), `FAST_CHECK_CHANGED_FILES`(이번 피처가 바꾼 파일 목록 파일, 변경 파일만 검사할 때. 경로는 인용 없는 실제 문자열, 한글 포함 그대로) |
| 타임아웃 | 명령은 자기 프로세스 그룹에서 돌고, 제한을 넘기면 그룹 전체를 TERM → KILL 로 정리한 뒤 실행 오류로 처리한다 |

기존 도구의 종료 코드가 이 계약과 다르면 프로젝트에 얇은 어댑터 스크립트를 둔다. 예(도구가 위반을 2, 내부 오류를 다른 값으로 알리는 경우):

```bash
#!/usr/bin/env bash
# scripts/convention-check.sh — 변경 파일만 검사하고 종료 코드를 0/1/그 외로 옮긴다
files="$(grep -E '\.(ts|tsx)$' "$FAST_CHECK_CHANGED_FILES" || true)"
[ -n "$files" ] || exit 0                      # 검사 대상 없음 = 정상
printf '%s\n' "$files" | xargs my-linter --no-fix   # 자동 수정 옵션은 끈다(읽기 전용)
case $? in 0) exit 0;; 2) exit 1;; *) exit 3;; esac
```

**실행 시점**: 리뷰어를 부르기 직전마다 한 번 실행한다. 모든 구현 단위가 끝난 뒤 첫 리뷰 전, 수정자(Fixer) 뒤 다음 리뷰 전, 다른 수정 경로(verify 실패의 워커 수정·review-gap 워커)에서 리뷰로 돌아올 때, 재개 시, 기존 승인을 재사용하기 전이 여기에 해당한다. unit 마다 돌지 않으며 unit 의 targeted test 와 최종 `TEST_CMD`/`LINT_CMD` 는 그대로다. 과거 통과 기록으로 검사를 건너뛰지 않는다(성공 캐시 없음).

**결과와 복구**

- 통과 → 리뷰어 호출.
- 규칙 위반 → 리뷰어를 부르지 않고, Feature Worker 세션의 수정 턴 1회(진단 로그 전달) → 재검사 → 통과한 코드만 리뷰. 한도는 `MAX_TEST_RETRIES`(피처 누적, verify 재시도와 따로). 소진되면 `NEED_USER(FAST_CHECK_RETRIES_EXHAUSTED)` 로 멈춘다. 진단(`.agent-work/fast-check/check-NNNN.log`)을 보고 직접 고치거나 검사 쪽을 고친 뒤 같은 명령으로 재실행하면 검사부터 다시 돈다.
- 실행 오류(도구 누락, 타임아웃, 계약 밖 종료 코드, 읽기 전용 위반) → 자동 수정 없이 `NEED_USER(FAST_CHECK_ERROR)`. 원인을 고치고 같은 명령으로 재실행.
- 워커 수정이 범위 밖을 건드리면 `SCOPE_VIOLATION`, 규칙이 합의 문서·conventions 와 충돌하거나 모호하면 `UNDECIDED`(사용자 결정)다. 기존 경로 그대로다.
- 수정 턴이 도중에 끊겼거나(러너 강제 종료) 범위 위반으로 멈춘 뒤 그대로 재실행하면, 검사·모델 호출 전에 그 턴부터 판정한다. 범위 밖 변경이 남아 있으면 다시 `SCOPE_VIOLATION`, 완료를 확인할 수 없는데 코드가 바뀌었으면 `WORKER_OUTCOME_UNCERTAIN`(호출 전 tree 로 되돌린 뒤 재실행), 미결정이 기록되기 전에 끊겼으면 그 질문을 다시 기록해 `UNDECIDED`. 끝난 수정 턴은 재실행으로 다시 확정돼도 한도를 한 번만 쓴다.
- 실패 상태에서는 승인이 생기지 않으므로 verify, DONE, finalize 로 넘어갈 수 없다. 체크포인트나 `run-state.json` 을 지우거나 고쳐서 넘기지 않는다.

진행 중인 피처가 있을 때 검사를 새로 켜거나 끄지 않는다(워커 세션 계약에 포함되어 다음 워커 호출이 `WORKER_SESSION_MISMATCH` 로 멈춘다).

## 검증 게이트: Unit 정적 검사, 위험도별 추가 검증, DONE 사후 분석 (선택)

결정론적으로 잡을 수 있는 문제를 LLM 호출 전에 막고, 통과 여부를 모델의 주장 대신 실제 실행 결과로 증명하는 선택 기능이다. 셋 다 새 에이전트, 리뷰어, 수정 루프, 재시도 한도를 추가하지 않고, 설정하지 않으면 종전 흐름 그대로다. 전체 계약은 `references/pipeline-contracts.md` 의 "Unit 정적 검사 · 위험도별 추가 검증"·"DONE 뒤 사후 분석 보고서".

```
Worker(unit) → [UNIT_CHECK_CMD] → targeted test → … 모든 unit → [FAST_CHECK_CMD] → Reviewer → [RISK_VERIFY_CMD] → TEST_CMD/LINT_CMD → DONE → post-run-report.json
```

**설정**: 프로젝트의 `.claude/feature/config.sh`(둘 다 기본 빈 값 = 미설정, 줄이 없는 기존 config.sh 도 미설정으로 동작).

```bash
UNIT_CHECK_CMD="scripts/unit-check.sh"     # 빠르고 국소적인 규칙만. UNIT_CHECK_TIMEOUT_SEC=120
RISK_VERIFY_CMD="scripts/risk-verify.sh"   # 위험도 판정 + 그 위험도의 추가 검증. RISK_VERIFY_TIMEOUT_SEC=600
```

시작할 때 러너가 `[CHECKS] UNIT_CHECK=… FAST_CHECK=… RISK_VERIFY=… TEST=ENABLED LINT=ENABLED` 한 줄로 유효 설정을 보여 준다. 빠지면 안 되는 검사는 `REQUIRED_CHECKS="UNIT_CHECK FAST_CHECK"` 처럼 적어 두면, 그 명령이 비어 있을 때 모델 호출 0회로 `ENV_ERROR` 로 멈춘다(허용 값 `UNIT_CHECK FAST_CHECK RISK_VERIFY`, 빈 값·줄 없음 = 종전 그대로).

명령 계약은 프로젝트 빠른 검사와 같다(worktree 루트 실행, exit 0 정상 / 1 위반 + 진단 출력 / 그 외·타임아웃 실행 오류, 읽기 전용, 성공 캐시 없음). 검사 도구와 규칙은 프로젝트가 소유한다. 스킬에는 언어·프레임워크 규칙이 없다.

**환경 실패의 구분**: 테스트가 일반 실패 코드로 끝나도 로그에 `TEST_ENV_FAILURE_PATTERN`(확장 정규식, 기본값은 외부에서 멈춘 Gradle 데몬과 Docker 없음)이 있으면 코드 실패로 세지 않는다. 수정 턴과 한도 차감 없이 `UNIT_TEST_INCONCLUSIVE`·`VERIFY_INCONCLUSIVE` 로 멈춘다. 빈 값이면 이 판정을 하지 않는다.

**테스트 실행 한도**: unit targeted test 는 `TARGETED_TEST_TIMEOUT_SEC`(초, 기본 1800), 최종 verify 는 `VERIFY_TIMEOUT_SEC`(초, 기본 3600, TEST_CMD+LINT_CMD 합산) 안에서 자기 프로세스 그룹으로 돈다(환경 변수 우선, 양의 정수가 아니면 `ENV_ERROR`, 계약 지문 비포함). 한도를 넘기면 러너가 그룹을 끝내고 `TIMEOUT` 으로 본다.

테스트 명령의 종료 코드 계약: 124 = 하위 실행기의 시간 초과 → `UNIT_TEST_TIMEOUT`/`VERIFY_TIMEOUT`, 125 = 실행기가 결과를 확정하지 못함·129 이상 = 신호 종료 → `UNIT_TEST_INCONCLUSIVE`/`VERIFY_INCONCLUSIVE`. 모두 수정 턴 없이 `NEED_USER` 로 멈추고, 0 은 통과, 그 밖의 코드는 기존 수정 루프다. 기준선·최종 verify 의 `TEST_CMD`·`LINT_CMD` 는 `bash -o pipefail -c` 로 돈다. `false | tail -1` 은 실패(exit 1)이고, 필터가 먼저 끝나 앞 단계가 SIGPIPE 로 끝난 `yes | head -1` 은 신호 종료(141)라 검사 불가다.

이 저장소의 스모크 실행기 `tests/run-smokes.sh` 는 스모크마다 `SMOKE_TIMEOUT_SEC`(기본 1200) 한도를 두고 TIMEOUT(한도 초과·스모크 exit 124) 124 → 누락·결과 불명(스모크 exit 125·신호 종료)·설정 오류 125 → 실패 1 → 통과 0 으로 끝난다. 상세는 `references/pipeline-contracts.md` 의 "테스트 실행 한도".

**기준선 사전 검사(기본 켜짐)**: `BASELINE_CHECK` 가 0 이 아니면(기본 1, 설정 줄이 없어도 1) 워커가 코드를 바꾸기 전 tree 에서 TEST_CMD 와 LINT_CMD 를 `VERIFY_TIMEOUT_SEC` 합산 한도로 따로 돌린다. TEST_CMD 가 실패해도 LINT_CMD 를 돌리고, 명령마다 상태(PASS·FAIL·TIMEOUT·INCONCLUSIVE·NOT_RUN)·원인·exit 를 기록한다. 도는 시점은 둘이다. 첫 유료 호출 전(design/impl 단계에서 시작하고 워커 기준선이 아직 없을 때)과 워커 진입 때(워커 기준선을 처음 기록하기 직전, 재사용 없이 늘)다. 워커 기준선은 PASS 뒤에만 기록한다. 기준선에서 이미 실패(`BASELINE_CHECK_FAILED`), 검사 불가(`BASELINE_CHECK_INCONCLUSIVE`), 검사가 작업 트리나 git index 를 바꿈(`BASELINE_CHECK_BYPRODUCT`, 되돌리지 않음)이면 모델 0회로 멈추고 아무것도 바꾸지 않는다. 실패 때 선택지는 셋이다. ① 워커 전에 피처 worktree 에서 고친다(다음 실행이 새 tree 를 다시 검사하고 수정은 피처 diff 에 들어간다) ② 합의 전에 정상 계약 절차로 계약 범위에 넣는다 ③ 최종 verify 는 그대로 통과해야 함을 알고 `BASELINE_CHECK=0` 으로 끈다. 결과는 `.agent-work/baseline-check.json`(version 5)에 남는다. 첫 유료 호출 전에는 tree·index·`TEST_CMD`·`LINT_CMD`·환경 키(명령에 상속된 환경 변수의 sha256; 내부 재개 ID는 검사에도 넘기지 않음)·ignored 입력 digest(worktree 의 ignored 파일 종류·경로·내용·실행 권한, `.agent-work` 제외)가 모두 같은 PASS 기록이 있을 때만 다시 돌리지 않는다. digest 를 계산하지 못하거나 기록을 읽지 못하면 다시 돈다. 설치된 도구 같은 worktree 밖 입력은 확인할 수 없어 워커 진입 때 늘 다시 돈다. 피처마다 전체 테스트가 한두 바퀴 더 도는 비용이 있다. 끄면(`BASELINE_CHECK=0`) 시작할 때 `[CHECKS]` 줄에 `BASELINE=OFF` 가 나오고 기존 실패는 검사하지 않은 것이다. 기존 프로젝트 config 는 고치지 않는다 — 옛 템플릿 줄 `BASELINE_CHECK="${BASELINE_CHECK:-0}"` 이 있으면 꺼진 채다.

**무진행 감시**: 러너를 백그라운드로 띄울 때 `bash <skill_dir>/scripts/runner-watch.sh <피처 worktree> [--stall-sec 1200] [--also <경로>] [--startup-sec 60]` 를 함께 띄우면(러너보다 먼저 띄워도 된다. 시작 대기 뒤 없으면 `START_TIMEOUT`) `.agent-work` 가 한도 넘게 안 바뀔 때 `[RUNNER-WATCH] STALL`(러너, 자손 CPU, 경과 시간 포함)을 한 번 알리고, 신호는 보내지 않는다(STALL 은 실패 확정이 아니다. 중단은 사용자 결정 뒤 러너와 자손 전체를 TERM 하고 같은 명령으로 재실행).

**Unit 정적 검사**: unit 워커 턴 뒤 그 unit 이 바꾼 파일(`UNIT_CHECK_CHANGED_FILES`)을 대상으로 한 번 돈다. 위반은 targeted test 실패와 같은 수정 턴 1회로 함께 고친다(한도 `MAX_TEST_RETRIES` 공유, 둘 다 실패해도 워커를 두 번 부르지 않는다). 실행 오류·읽기 전용 위반은 워커 없이 `UNIT_CHECK_ERROR`.

```bash
#!/usr/bin/env bash
# scripts/unit-check.sh (예: 변경 파일만 검사하는 어댑터) — 자동 수정 옵션을 쓰지 않는다
files=(); while IFS= read -r f; do case "$f" in *.ts|*.tsx) [ -f "$f" ] && files+=("$f");; esac; done < "$UNIT_CHECK_CHANGED_FILES"
[ "${#files[@]}" -gt 0 ] || exit 0
npx eslint --no-fix "${files[@]}"; rc=$?          # eslint: 0 정상 / 1 위반 / 2 실행 오류 — 계약과 같다
exit "$rc"
```

무엇을 어디에 둘지: Unit 검사 = 변경 파일의 formatter 검사, lint, 국소 규칙 / 빠른 검사 = 전역 아키텍처 의존성·전체 범위 규칙 / 위험도 검증 = 기본 테스트가 다루지 않는 위험. 같은 비싼 검사를 두 곳에 걸지 않는다.

진행 중인 피처에서 `UNIT_CHECK_CMD` 를 켜거나 바꾸면: 이미 완료된 unit 은 워커 재호출 없이 새 명령으로 검사만 다시 돌고(통과하면 체크포인트 유지, 위반이면 `UNIT_CHECK_STALE_VIOLATION` 으로 사용자에게), 남은 unit 은 새 명령을 따른다. 워커 세션 전제는 바뀌지 않는다.

**위험도별 추가 검증**: 리뷰 승인 뒤 프로젝트 명령 하나가 변경(`RISK_VERIFY_CHANGED_FILES`)의 위험도를 정하고 필요한 검증을 직접 실행한 다음 결과 JSON 을 `$RISK_VERIFY_RESULT` 에 쓴다.

```bash
#!/usr/bin/env bash
# scripts/risk-verify.sh (예) — 경로 규칙은 프로젝트가 정한다
level=LOW; checks='[]'
if grep -qE '^src/(auth|payment)/' "$RISK_VERIFY_CHANGED_FILES"; then
  level=HIGH
  npm run test:authz-bypass || { echo "[authz-bypass] 권한 우회 테스트 실패"; exit 1; }   # 위반 = exit 1 + 진단
  checks='[{"name":"authz-bypass","status":"PASS"}]'
elif grep -qE '^db/migrations/' "$RISK_VERIFY_CHANGED_FILES"; then
  level=UNKNOWN                                    # 규칙으로 판정할 수 없으면 추측하지 않는다 → 사용자에게
fi
printf '{"risk_level":"%s","checks":%s}\n' "$level" "$checks" > "$RISK_VERIFY_RESULT"
```

| 결과 | 처리 |
|---|---|
| exit 0 + `risk_level` LOW, MEDIUM, HIGH, CRITICAL | 통과 → `TEST_CMD` |
| exit 1 + 진단 | 위반 → 기존 워커 수정 1회 → 리뷰 재승인 → 재검증(한도는 최종 테스트 수정과 공유). 남으면 `RISK_VERIFY_RETRIES_EXHAUSTED` |
| exit 0 인데 결과 JSON 없음·형식 오류, 그 외 종료 코드, 타임아웃, 소스·index 변경 | 실행 오류 → `RISK_VERIFY_ERROR`(위험도를 LOW 로 가정하지 않는다, 자동 수정 없음) |
| `risk_level` UNKNOWN 또는 `needs_human: true` | `RISK_VERIFY_NEEDS_USER`: 모델에게 추측시키지 않고 사용자에게 |

위험도가 높다는 이유만으로 LLM 을 더 부르지 않는다. 사람의 확인을 받는 방법(승인 기록 등)은 프로젝트의 검증 명령이 정한다.

**DONE 사후 분석**: DONE 직후 `.agent-work/post-run-report.json` 이 생긴다(모델 호출 0회, 기존 기록 집계).

- `cost_summary`: `usage-summary.json` 과 같은 숫자 + 워커 수정 턴·리뷰어 재호출·수정자 비용, 전체 모델 호출 수, 실행 시간. 보고 비용(reported)과 추정 비용(estimated)을 섞지 않고, 관측하지 못한 호출은 0 으로 적지 않고 `cost_unknown_invocations` 에 센다. 기계적 검증이 막은 횟수는 적지만 "절감액"은 계산하지 않는다(`counterfactual_savings.usd: null`).
- `verification_summary`: unit 단계와 feature 단계의 검증 결과를 나눠 적는다(미설정은 SKIPPED, 기록 없음은 미관측).
- `worker_sessions`(보고서 버전 2): 워커 세션 세대·unit 별 지표. `usage_summary` 의 `by_worker_generation`, `by_unit` 값을 그대로 옮긴다(다시 계산하지 않는다).
  - `generations` 는 세대 오름차순으로 `generation`·`invocations`·`api_requests`(num_turns 합)·`api_requests_unobserved_invocations`·`cache_read`·`cache_write`·`output`·`estimated_cost_usd`·`cost_unknown_invocations`·`usage_unobserved_invocations`·`context_peak_max`·`context_compactions`·`compaction_pre_tokens_max`, `units` 는 unit 순서로 같은 지표(세대 제외), `rotations` 는 `worker-session.json` 의 교체 기록(없으면 `[]`).
  - 세대·unit 표식은 native 워커 행만 가지므로 이 기능 이전 기록·다른 backend 의 워커 행은 여기에 없다.
- `record_integrity`: 집계에 쓴 실행 기록(JSONL)에 읽을 수 없는 줄이 있으면 `complete:false` 와 파일별 줄 수를 적는다. 그때의 집계는 읽힌 줄만 센 것이다(항목별 `corrupt_records`). 손상과 미관측은 구분된다. `usage.jsonl` 이 손상돼도 보고서는 만들어지고, 비용은 읽힌 줄만의 하한값으로 표시된다(`cost_summary.unreadable_usage_records`·`totals_are_lower_bound`, 읽지 못한 호출은 0 달러가 아니다).
- `failure_analysis`: 관측된 실패 유형, 횟수, 근거 경로. `root_cause` 는 직접 증거가 없으면 `UNKNOWN` 이다.
- `rule_candidates`: 같은 오류가 반복됐다는 근거가 기록에 있을 때만 만드는 개선 후보(`CODEBASE_CONSTRAINT`, `STATIC_CHECK`, `RUNTIME_TEST`, `LLM_REVIEW_REQUIRED`, `NEEDS_HUMAN_ANALYSIS`). 검사 진단 줄을 `[rule-id] 경로:줄: 내용` 형식으로 내면 같은 규칙의 반복을 식별한다. `auto_promote` 는 항상 `false` 다. DONE 뒤 코드, conventions, 검사 규칙을 자동으로 고치지 않으며, 개선은 사용자가 골라 별도 작업으로 한다. Feature 간 반복 여부는 확인하지 않는다(`unverified`).

보고서 생성이 실패해도 DONE 은 그대로다(경고 + `post-run-report.error.log`). 이미 DONE 인 피처를 다시 실행하면 모델·검증 명령을 부르지 않고, 보고서가 없을 때만 다시 만든다.

**제한과 비용상 트레이드오프**

- Unit 검사·위험도 검증은 캐시하지 않는다: unit 검증 회차마다, verify 에 들어올 때마다 명령을 다시 실행한다(LLM 호출은 없고 프로젝트 명령의 실행 시간이 든다). 느린 검사를 `UNIT_CHECK_CMD` 에 두면 unit 수만큼 반복된다.
- 완료 unit 의 검사 증거는 명령(`cmd_sha256`), 검사 대상 코드(`subject_fingerprint`: 그 unit 의 scope 안 내용), 정책 입력(`policy_fingerprint`: 어느 unit 의 scope 에도 없는 파일 + 명령이 가리키는 검사 스크립트 + `UNIT_CHECK_POLICY_PATHS` 로 선언한 경로)에 묶인다.
  - 검사 뒤 그 코드가 바뀌거나(뒤 unit, 수정자, worker-fix, 수동 수정) 검사 스크립트·규칙이 바뀌면 review·verify 앞에서 워커·리뷰어 호출 없이 그 unit 의 검사만 다시 돈다(위반이면 `UNIT_CHECK_STALE_VIOLATION`). 수정자가 바꾼 경우도 다음 리뷰어 호출 전에 재검사한다(위반 코드에 리뷰어 호출을 쓰지 않는다).
  - 다른 unit 의 scope 에만 속한 변경은 재검사를 일으키지 않는다. 그래서 이번 피처의 unit 이 직접 고치는 규칙·설정 파일(어느 unit 의 scope 안에 있는 검사 정책)은 `config.sh` 의 `UNIT_CHECK_POLICY_PATHS="config/lint-rules.yml …"` 에 적어야 그 파일이 바뀔 때 완료 unit 을 다시 검사한다(적지 않으면 과거 PASS 가 재사용된다. 하네스는 검사기가 무엇을 읽는지 모른다).
  - 적은 경로가 작업 트리에 없으면(오타) 워커를 부르기 전에 `ENV_ERROR` 로 멈춘다. 첫 unit 이 만들 파일(그 unit 의 scope 안)만 그 unit 의 검사 때까지 유예한다.
  - gitignore 된 설정·전역 도구 버전처럼 작업 트리 밖의 입력과 다른 unit 의 코드를 함께 읽는 교차 파일 규칙도 지문에 없다. 그 범위는 캐시 없는 빠른 검사, 리뷰, 최종 테스트가 맡는다.
- 검사·검증이 파일이나 git index 를 바꾸면(읽기 전용 위반) 그 변경이 실제로 되돌려질 때까지 재실행이 다시 멈춘다(Unit 검사: 바뀐 경로 + index / 위험도 검증·빠른 검사: index). 다른 파일을 더 고치거나 검사 명령만 고치는 것으로는 풀리지 않는다. 자동 원복은 없다.
- 위험도 검증의 결과 JSON 은 형식(`checks[].name`, `status` PASS/FAIL/SKIPPED, `reasons[]` 문자열)과 종료 코드의 일관성을 검사한다: `checks` 에 FAIL 이 있는데 exit 0 이면 통과로 보지 않고 `RISK_VERIFY_ERROR`(`RESULT_INCONSISTENT`)로 처리한다.
- 위반 하나는 워커 수정 턴 하나를 쓴다(unit 한도·verify 한도 공유). 검사가 엄격할수록 리뷰어가 볼 위반은 줄지만 수정 턴과 `*_RETRIES_EXHAUSTED` 중단은 늘 수 있다.
- 위험도 판정의 정확도는 프로젝트 명령에 달려 있다. 스킬은 결과 JSON 의 형식과 UNKNOWN 처리만 강제한다.

## 계약 작성 계획과 프로젝트 계약 preflight

잘못된 구현 계약이 워커까지 내려가기 전에 걸러 내는 장치다. 구조 검사와 계약 작성 계획은 항상 동작하고, preflight 는 선택이다.

- **구조 검사(항상)**: 러너는 구현 계약 초안을 받을 때 파일 연산(`CREATE`/`MODIFY`, 삭제는 거부), 결정이 요구하는 변경 경로, 위임 결정의 소유 unit 을 실제 작업 트리와 unit 에 대조한다. 틀리면 검증자와 워커를 부르기 전에 `CONTRACT_DRAFT_INVALID` 로 돌아온다. 업데이트 전에 구현 계약을 수용한 피처는 이전 형식의 규칙으로 계속된다.
- **계약 작성 계획(항상)**: 구현 계약을 쓰거나 고치는 반환마다 `.agent-work/contract-plan.json` 에 실제로 도는 검사와 시점, 선언된 정책 경로, 역할별 허용 연산을 적고 그 경로를 알린다. 안내일 뿐 판정이 아니다.
  - 검사가 읽는 규칙 파일은 `LINT_POLICY_PATHS="config/lint-rules.yml"` 처럼 선언한다(`TEST_POLICY_PATHS`, `LINT_POLICY_PATHS`, `FAST_CHECK_POLICY_PATHS`, `RISK_VERIFY_POLICY_PATHS`). 선언이 없으면 명령 문자열에서 추측하지 않고 `unknown` 으로 적는다.
- **프로젝트 계약 preflight(선택)**: 구조 검사를 통과한 구현 계약을 수용하기 직전에 프로젝트 명령을 한 번 실행한다. unit, 리뷰, 최종 검증에서는 돌지 않는다.
  - 예를 들어 필수 경로(만들거나 바꾸는 요소의 등록·연결·테스트 파일이 같은 unit 이나 앞 unit 의 changes 에 있는지)와 대상 환경 전제(계약이 기대는 쿼리 계획·제약·fixture 가 실제 대상 환경과 입력에서 성립하는지) 를 검사할 수 있다. 하네스는 이런 규칙을 갖지 않는다.

```bash
CONTRACT_PREFLIGHT_CMD="scripts/contract-preflight.sh"   # 피처 worktree 루트에서 실행된다
CONTRACT_PREFLIGHT_TIMEOUT_SEC=120                        # 제한 시간(초). 넘으면 실행 오류
```

| 항목 | 내용 |
|---|---|
| 입력 환경 변수 | `CONTRACT_PREFLIGHT_CONTRACT`(후보 계약 JSON), `CONTRACT_PREFLIGHT_BASE_TREE`(변경 연산의 기준 git tree), `CONTRACT_PREFLIGHT_PLAN`(계약 작성 계획), `CONTRACT_PREFLIGHT_ROOT`(worktree 루트) |
| 결과 | `CONTRACT_PREFLIGHT_RESULT` 경로에 `{"version":1,"items":[{"status":"PASS\|FAIL\|UNKNOWN","code":"…","message":"…","record_id":"DEC-003","path":"src/x","check":"FAST_CHECK_CMD"}]}` 를 항상 쓴다. FAIL 과 UNKNOWN 은 `record_id` 나 `path` 중 하나가 필수다 |
| exit 0 | 계약 오류 없음. UNKNOWN 항목이 있으면 수용하되 통과가 아니라 `UNKNOWN` 으로 기록한다 |
| exit 1 | 계약 오류. FAIL 항목마다 `CONTRACT_PREFLIGHT_VIOLATION` 진단을 내고 후보를 거부한다 |
| 그 외 | 다른 종료 코드, 타임아웃, 결과 누락이나 모순, 소스·git index 변경은 `CONTRACT_PREFLIGHT_ERROR` 로 멈추고 수용하지 않는다. 바뀐 파일은 원복하지 않는다 |

`--contract-impact` 는 이 명령을 실행하지 않고 `NOT RUN` 이나 `SKIPPED` 로만 보여 준다. 설정 줄이 없는 기존 `config.sh` 는 빈 값과 같게 동작한다. 상세 계약: `references/pipeline-contracts.md` 의 "계약 작성 계획", "프로젝트 계약 preflight".

## 검사 계획 사전 전달과 검사 진단 요약

`UNIT_CHECK_CMD` 나 `FAST_CHECK_CMD` 를 설정했으면, 러너는 워커를 부르기 직전에 설정값만으로 작은 검사 계획(`.agent-work/units/<id>/check-plan.json`)을 만들어 워커 프롬프트에 경로와 짧은 요약을 싣는다. 워커는 코드를 쓰기 전에 어떤 결정론적 검사가 언제 도는지, 선언된 규칙·설정 파일이 어디 있는지 안다. 목적은 뻔한 위반 때문에 드는 수정 턴(unit test-fix · check-fix)을 줄이는 것이다.

- 검사 명령·모델을 추가로 부르지 않는다. 실제 검사는 종전 위치(Unit 검사 = unit 워커 턴 뒤, 빠른 검사 = 모든 unit 뒤 리뷰 직전)에서 그대로 다시 돌고 종료 코드로 판정한다. 계획은 사전 안내일 뿐이다.
- 명령 문자열에서 규칙을 추측하지 않는다. 규칙 경로는 `UNIT_CHECK_POLICY_PATHS` 와 명령 문자열에 나온 작업 트리 파일만 싣고, 없으면 `unknown` 으로 적는다. 규칙을 사람이 읽을 문서로 정리해 두었으면 `CHECK_GUIDE_FILE="docs/check-guide.md"` 처럼 worktree 상대 경로를 적는다. 본문은 프롬프트에 붙지 않고 경로만 간다. 틀린 경로는 워커 호출 전에 멈춘다.
- 두 검사와 안내 문서가 모두 미설정이면 계획 파일도 프롬프트 블록도 없다.
- 검사가 위반·오류로 끝나면 원본 로그 옆에 8 KiB 이하의 요약(`check-NNNN.log.digest.json`: 후보 줄, 마지막 줄, 잘림 여부, 원본 경로)이 생긴다. 수정 턴은 요약을 먼저 보고 필요할 때만 원본을 읽는다. 원본 로그, 실행 기록, 판정은 그대로다.
- 워커 프롬프트 템플릿(`worker-unit.md`)이 바뀌었으므로, 이 버전으로 올리기 전에 워커 단계에 들어간 진행 중인 피처는 `WORKER_SESSION_MISMATCH` 로 멈춘다(워커 세션 계약 지문). 이전 버전에서 마치거나 `--new` 로 시작한다. 처리되지 않은 native 요청은 `NATIVE_STALE_REQUEST` 가 된다. native 요청을 발행한 뒤 검사 명령·제한 시간·안내 문서 내용이나 워커가 고칠 수 없는 선언 정책 파일이 바뀌어도 같다(워커가 자기 scope 안의 규칙 파일을 고친 것은 해당하지 않는다).
- 토큰·비용 절감 폭은 실모델로 재지 않았다. mock 실측: 2 unit 피처에서 unit 워커 첫 턴 프롬프트는 계획 블록만큼(약 1.2 KB) 늘고, 10,001 줄(369 KB) 검사 로그의 수정 턴 진단 묶음은 약 4 KB 다.

상세 계약: `references/pipeline-contracts.md` 의 "검사 계획 사전 전달 · 검사 진단 요약".
