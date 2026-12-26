# 산출물, 사용량, 비용 예산

## 산출물 (`.agent-work/`, gitignore 대상)

| 파일 | 내용 |
|---|---|
| `request.txt` | 사용자 요구 원문(최초 1회 뒤 불변) |
| `contract-draft.toon` (+ `.base`) | 오케스트레이터의 계약 초안(TOON). 러너가 시작 때 수용 |
| `feature-contract.json` / `contract-state.json` | 계약 정본(canonical JSON) / 정본·원장 무결성 checkpoint(러너 전용) |
| `implementation-units.json` / `.lock.json` | 구현 단위 manifest(기능 단위, 배열 순서 = 실행 순서) / 워커 진입 시 확정한 불변 사본 |
| `units/<id>/` | unit 별 체크포인트: `unit.json`, `scope.json`, `before.tree`, `worker-before/after.tree`, `worker-result.json`, `targeted-test-NN.log`, `done.json`(version 2: `spec_hash` + `unit_contract_fingerprint`), `done-tree.json`(완료 시점 tree, `done.json` 과 같은 `completed_at` 으로 묶임, native 경계 재평가의 이관 기준), `contract/`(유효 계약 스냅샷: `baseline/`, `first/`, `history/`, `contract.json`), `worker-contract.json`(마지막 워커 턴이 받은 계약 지문), `changed-contract.diff`(재개 턴에 준 실제 diff) |
| `unit-contract-impact.json` | 사용자가 쓰는 영향 확정 `{version:2, target_fingerprint, affected_units, unaffected_units}`. `target_fingerprint` 는 판단 당시 확정 대상 계약의 지문이고 적용 직전에 현재 값과 다시 대조한다. 러너가 적용 후 `unit-contract-impact.used.<시각>.json` 으로 옮긴다 |
| `unit-contract-impact.request.json` | 러너가 쓰는 확정 요청: 현재 `target_fingerprint` 와 대상 unit 별 상태·local/전역 계약 지문(적용되면 `.request.used.<시각>.json`) |
| `units/<id>/unit-check/`, `risk-verify/` | Unit 정적 검사 · 위험도별 추가 검증 실행 기록(설정했을 때만, 형식은 `fast-check/` 와 같고 `unit_id` / `risk_level`, `checks`, `needs_human` 이 붙는다). 수정 턴에 넘긴 진단 묶음: `units/<id>/unit-verify-NN.diag.log`, `risk-verify/check-NNNN.diag.log` |
| `units/<id>/targeted-test.history.jsonl`, `reviews/verify.history.jsonl` | targeted test · 최종 테스트/린트 실행 기록(append-only 증거, 재개 판정에 쓰지 않는다) |
| `post-run-report.json` | DONE 뒤 사후 분석(비용·검증·실패 회고·규칙 개선 후보, 모델 호출 0회). 생성 실패 진단은 `post-run-report.error.log` |
| `fast-check/` | 프로젝트 빠른 검사 실행 기록(설정했을 때만): `check-NNNN.log`(명령 출력 원본), `check-NNNN.changed-files.txt`, `last.json`/`history.jsonl`(status PASS/VIOLATION/ERROR, kind, cmd, cwd, exit_code, duration_sec, tree 전후, modified_paths). 워커 수정 턴 결과는 `check-fix-NN-result.json` |
| `reviews/invalid-review.json` | 리뷰어 출력 계약 위반 기록(`REVIEW_OUTPUT_INVALID`): attempt/round, 원본 경로, 결과 SHA256, invocation id, 리뷰 입력 지문(작업 트리, 범위, 직전 리뷰, conventions + 계약 문서 request/design/implementation/approach/decisions 내용 해시), 검사기 버전, 위반 배열. 재검증으로 수용될 때는 세션 확정과 체크포인트 전환이 끝난 뒤에만 `REVALIDATED` 로 닫힌다 |
| `run-state.json` / `worker-result.json` | 러너 상태(재개 힌트) / 워커 결과 JSON(`DONE`/`UNDECIDED`, `undecided`, `delegated_choices`, `tests`: 모든 unit 완료 후 unit 결과를 합친 것) |
| `worker-baseline.tree` | 워커 진입 직전 작업 트리의 git tree SHA. 리뷰 diff 와 `new_file_roots` 소유권 판정의 시점 기준선(변경 소유권 증거가 아니며 원복 근거로 쓰지 않는다) |
| `contract-plan.json` | 구현 계약을 쓰는 오케스트레이터용 계획: 실제 검사, 정책 경로, 역할 권한(안내일 뿐 판정이 아니다) |
| `contract-evidence.json` | 계약이 바꾸는 경로·이름·문구를 적은 기존 테스트·검사·고정값 파일의 검색 결과(참고 정보일 뿐 판정이 아니다). 작성자가 더하는 검색어는 선택 파일 `contract-evidence.terms` |
| `contract-preflight/` | 프로젝트 계약 preflight 실행 기록(설정했을 때만, 형식은 `fast-check/` 와 같고 결과 `items` 가 붙는다) |
| `decisions.jsonl` | append-only 원장: USER_DECISION(`--record-decision` 또는 오케스트레이터) + DISPOSITION(러너가 붙인 디자이너·수정자 처분) |
| `user-escalation-resume-<target>.json` | design/impl 합의 에스컬레이션의 사용자 수리 체크포인트: 사유·마지막 리뷰(경로+해시)·blocker 사본·발생 시점 지문·답 줄·수리 지문, `WAITING_USER` → `USER_RESOLVED`(검증자 PASS 아님) / `SUPERSEDED` |
| `reviews/` | 라운드별 판정 JSON (`validator-design-*`, `validator-impl-*`, `impl-attempt-*/reviewer-*`) |
| `state.json` / `usage.jsonl` / `live.log` | 단계 상태 / invocation 별 usage telemetry / 실시간 로그 |
| `cli-anomalies.jsonl` / `worker-outcome.guard.json` / `designer-scope.guard.json` | CLI 종료코드 불일치 복구 기록(append-only: role, cli, label, raw_exit_code, recovery=STRUCTURED_RESULT\|FORWARD_TO_VALIDATOR\|FORWARD_TO_REVIEWER·evidence; `usage.jsonl` 의 raw exit_code/success 는 그대로) / 결과 없는 불확실 워커 변경의 fail-closed 가드(호출 전 tree) / 디자이너의 문서 밖 source 변경 가드(호출 전 tree). codex read-only 결과는 invocation 전용 임시 `-o`(`<out>.invocation-<id>.tmp`)에만 쓰이고 usable 할 때만 `<out>` 으로 옮겨진다 |
| `parent-usage.jsonl` / `explore-usage.jsonl` / `native-agent/usage-reobservations.jsonl` | 부모 세션 요청 원장 / 부모가 직접 띄운 Explore 원장 / native 호출 전사의 재관측 기록. 모두 append-only 이고 식별자, 수치, 해시, 사유만 담는다 |
| `usage-collection.json` / `usage-summary.json` | 마지막 수집의 부분별(부모, native, Explore) 결과와 불완전 사유 / 비용 요약(`feature_total` 포함). 다시 만들 수 있는 파생 기록이다 |
| `notify-done.sent` | ntfy 완료 알림 발송 마커(피처당 1회). 있으면 `done` 재진입에도 재발송하지 않는다. `--new` 가 archive 로 옮겨 새 피처는 다시 발송된다 |
| `archive/` | 이전 피처 산출물 보관 (새 피처 시작 시 자동 이동) |
| `feature.json` | (피처 worktree) 부트스트랩 기록: version 2: branch, worktree, source_root, head, `snapshot_tree`, `bootstrap_tree`(finalize 기준선 B), mode, created_at |
| `archive/worktree/<id>/<timestamp>/` | (원본) finalize 기록: `manifest.json`, `feature.patch`(B→F), `finalize.json`(status·B/O/F/merge tree, `source_after_tree`, cleanup, 충돌 목록), `agent-work/`(worktree 산출물 사본) |

## usage telemetry (`usage.jsonl`)

`usage.jsonl` 한 행 = CLI invocation 한 번의 관측 telemetry. 세션 누계가 아니며, 같은 Claude 세션을 `--resume`해도 행은 invocation 별로 기록한다.
writer 는 append-only 원시 기록만 하고 session 별 delta, 누적 total, 가격 추정을 하지 않는다. 집계는 그 위에서 한다(`usage_summary` 또는 아래 jq).
세션은 key 로 관리하고 CLI 와 독립이다. key 는 stage/attempt 단위(`designer-design`/`designer-impl`, `reviewer-a01`, `fixer-a01`)이거나 Feature 단위(워커, `feature-worker` 세션 하나를 unit 턴으로 이어 쓴다, `worker-session.json` 저널)다. 합의 루프의 검증자만 호출마다 fresh 세션이다(`validator-<target>-round-NN-<invocation id>`).
같은 key 안의 라운드·재시도만 잇고(claude `--resume` / codex 는 원장 `.session-<key>.codex.json` 의 thread id 로 App Server `thread/resume`, legacy_exec 는 `exec resume <thread_id>`) 다른 stage/attempt 로는 대화 문맥을 넘기지 않는다(상태는 문서, JSON, 체크포인트, 지문으로만).
codex thread id 는 그 호출이 만든 thread 에서만 얻으며(App Server: `thread/start` 응답 / legacy_exec: 최초 실행 이벤트 JSONL 의 `thread.started`), resume 실패·원장 불일치·수용 미확인(App Server: 호출 기록 `.session-<key>.codex-turn.json` 의 상태 / legacy_exec: `.resume-pending.json` marker)은 새 세션으로 조용히 대체하지 않고 중단한다.
App Server 호출이 연 thread 는 호출이 끝날 때 보관(`thread/archive`)해 Codex 스레드 목록에 쌓이지 않게 하고, 재개 전에 원장의 thread id 로 되살린다(`thread/unarchive`: 판정·원장 불변, 불명 호출은 보관하지 않음. 상세는 `references/codex-app-server.md`).
Codex App Server 행(`source: codex-app-server`, `backend: codex_app_server`)은 `thread/tokenUsage/updated` 의 thread 누적값에서 그 호출의 turn 이벤트만 골라 `마지막 누적 − 기준 누적`(새 thread 는 0, 재개는 직전 호출 기록의 누적값)으로 낸다. 기준·이벤트가 없거나 손상되면 토큰·비용은 `null`(unknown)이다. `codex exec` 이벤트 파서에 넣지 않는다.

```json
{"invocation_id":"…","label":"impl-review-a01-round-01","role":"REVIEWER","cli":"claude","model":"claude-sonnet-5","session":"…",
 "cost_usd":1.2914188,"input_uncached":38,"cache_read":2509959,"cache_write":158503,"output":14701,"input_effective":2668500,
 "tokens_total":null,"num_turns":12,"duration_ms":123456,"duration_api_ms":110000,"exit_code":0,"success":true,"source":"claude-result","recorded_at":"…"}
```

- `input_uncached` 는 cache read/write 를 제외한 입력. `input_effective` = `input_uncached + cache_read + cache_write`. 진단 편의용 파생값이며 provider billing 공식 필드는 아니다.
- `context_last_turn`: 그 invocation 의 마지막 model 호출이 실제로 넣은 입력 = 그 시점의 컨텍스트 창 점유량.
  - claude 는 워커 호출을 `--output-format stream-json` 으로 받아(원본 `<raw>.stream.jsonl` 보존, `result` 이벤트가 정확히 하나일 때만 기존 단일 JSON 으로 추출. 0개/복수/파싱 실패는 `CLAUDE_RESULT_MISSING|MULTIPLE|INVALID` 로 결과를 만들지 않고 `WORKER_OUTCOME_UNCERTAIN` 가드 경로로 간다) 마지막 `assistant` 메시지 usage 의 입력 합, codex 는 이 invocation 의 `thread.started.thread_id` 와 파일명이 일치하는 rollout(`~/.codex/sessions/**/rollout-*-<thread_id>.jsonl`, 정확히 1개일 때만, 최근 파일을 집지 않는다) 마지막 `token_count.last_token_usage.input_tokens`(관측 전용, 완료 판정에는 쓰지 않는다).
  - `context_window` 는 모델 창 크기. 세션 교체 판단은 이 값을 먼저 쓴다.
- `input_per_turn` = floor(`input_effective` / `num_turns`): 턴당 평균 입력, `context_last_turn` 이 `null` 일 때의 근사 대체값(`num_turns` 없으면 `null`).
- `cache_read` 는 해당 invocation 안의 model turn 들에서 읽힌 cache 토큰 누계일 수 있다. 현재 context 크기로 보지 말고 `num_turns` 와 함께 해석한다.
- `null` 은 "관측 불가"를 뜻하며 0 과 다르다. codex 는 `codex exec --json` 이벤트 JSONL 의 `turn.completed.usage` 를 invocation 안에서 합산해 `input_uncached`/`cache_read`/`cache_write`/`output`/`reasoning_output`/`num_turns`/`tokens_total` 을 채운다(`source: codex-events`).
  - 비용은 provenance 로 나뉜다. `cost_usd` 는 provider 가 보고한 실제 비용(claude, codex 는 항상 null)이다.
  - `estimated_cost_usd` 는 codex 토큰 × 명시적 가격표(`codex_model_pricing`: OpenAI API Standard 2026-10-30 조회, USD/1M, 입력/캐시 입력/30분 캐시 쓰기/12시간 캐시 쓰기/출력: `gpt-6.2-astra` 8/0.4/10/20/40(장문 16/0.8/20/40/60, 2026-11-18 조회), `gpt-6-astra` 10/1/12.5/25/50(장문 20/2/25/50/75), `gpt-5.6-sol` 4/0.4/5/10/20(장문 8/0.8/10/20/30, 2026-11-30 까지 유지 예정 프로모션 단가, 2026-11-24 확인), `gpt-6-sol` 2/0.2/2.5/5/10(장문 4/0.4/5/10/15), `gpt-5.6-luna` 0.2/0.02/0.25/0.5/1.2(장문 ×2, 출력 1.8), `gpt-6-luna` 0.1/0.01/0.125/0.25/0.5(장문 ×2, 출력 0.75); 장문 = 요청 입력 > 272,000 이면 요청 전체; 정확한 ID 만 매칭, 가격표에 없는 모델은 null/`cost_kind: unknown`)의 API 표준 요금 기준 환산 추정치이며 실제 청구액이 아니다.
  - 수식(schema_version 4)은 turn 마다 `(uncached × input + cache_read × cached + cache_write(30m) × 30분 단가 + cache_write(12h, 분리 관측 시) × 12시간 단가 + output × output) / 1M`(uncached 는 0 이상으로 clamp 하고 캐시 쓰기 토큰을 일반 입력으로 다시 과금하지 않음, reasoning 은 output 의 부분집합이라 중복 가산 없음)이고, 단가는 표준 구간이다.
  - 장문 기준은 요청 단위인데 요청 단위 입력은 관측되지 않는다. turn(App Server 는 호출 delta) 입력이 기준 이하면 그 안의 요청도 모두 기준 이하라 표준 단가가 확정이고, 기준을 넘는 turn 은 장문 단가로 확정하지 않고 표준 단가 값을 하한으로 내며 그 turn 수를 `long_context_undetermined_turns` 에 적는다(`long_context_turns` 는 `null`, invocation 누적으로는 판정하지 않음).
  - 관측할 수 없는 과금 조건(캐시 쓰기 TTL → 30분 가정, service tier/리전 → standard 가정, 기준 초과 turn → `long_context_tier=undetermined` 하한)은 행의 `pricing_assumptions` 에 적힌다.
  - 실제로 시작한 모든 child invocation 은 행 1개를 남긴다. 결과 판정 실패(result 0개/복수/파싱 실패), usage 이벤트 없음(`USAGE_EVENTS_MISSING`), 이벤트 JSONL 에 JSON 아닌 줄 혼재(`USAGE_EVENTS_CORRUPT`, 정상 turn 이 섞여 있어도 합산하지 않음), `turn.completed.usage` 필수 필드 누락(`USAGE_FIELDS_INCOMPLETE`, `usage:{}` 는 0 이 아님)은 비용·토큰 `null` 의 `unknown` 행(`usage_observation_status`, `usage_error`, `raw_log`)으로 남고 0 달러로 숨지 않는다.
  - `usage_summary` 는 `reported_cost_usd`(= `cost_usd`), `estimated_cost_usd`, `combined_cost_usd_estimate`(둘의 합, 청구액 아님), `cost_unknown_invocations`, `usage_unobserved_invocations`, `pricing_bases`, `pricing_assumptions`(중복 없는 목록), `failed_invocations`(`success=false`), `long_context_undetermined_invocations`(하한 추정 호출 수)를 따로 내고 `by_cli`/`by_model` 도 준다.
  - 러너는 DONE 뿐 아니라 NEED_USER/NEED_DOCS/ENV_ERROR 로 멈출 때도, 예기치 않은 종료(EXIT trap, 1회)에도 같은 숫자로 비용 한 줄(자식 호출 건수, 메인 오케스트레이터 귀속 추정 또는 미관측, 중복 묶음 행 수, 실패 건수 포함)을 `live.log` 에 남기고 `usage-summary.json` 을 쓴다(usage.jsonl 도 귀속된 부모 요청도 없으면 빈 상태로 표시).
- CLI 가 실패해도 파싱 가능한 usage 가 있으면 `exit_code`/`success` 와 함께 기록한다. 같은 `label` 이 재시도되면 행이 여러 개이며 `invocation_id` 로 구분한다.
- 옛 행(`in`/`out`)은 rewrite 하지 않는다. `usage_summary` 는 두 형식을 함께 읽는다.
- `usage_summary [usage.jsonl]` 은 전체와 `by_role`/`by_label`/`by_session` 그룹마다 `invocations`, `cost_usd`, `cache_read`, `num_turns`, `output`, `cache_read_per_turn`(cache_read 합 ÷ num_turns 합, num_turns 를 보고한 행만; 없으면 `null`)을 낸다. 어느 역할, 호출, 세션이 cache read 를 만드는지 보는 관측값이며 임계치·자동 세션 교체 같은 판단은 하지 않는다.
- 같은 `invocation_id` 의 행(소비 기록 전 중단 뒤 재실행 등)은 하나로 묶어 관측이 가장 완전한 행(같으면 나중 행)만 세고, 묶여 빠진 행 수를 `duplicate_usage_rows` 로 낸다(`invocation_id` 없는 옛 행은 각각 따로). 재관측으로 보정한 행(`observation_revision`)이 있으면 그 번호가 가장 큰 행을 먼저 고른다. 사후 보고서도 같은 묶음을 쓴다.
- `num_turns` 의 뜻은 backend 마다 다르다(claude -p 보고 turn / codex exec `turn.completed` 수 / App Server 호출당 1 / native API 요청 수). 묶음의 행이 한 backend 일 때만 `num_turns`, `cache_read_per_turn` 이 값이고 섞이면 `null` 이며, backend 별 뜻·합·호출 수는 `num_turns_by_backend` 에, 묶음의 backend 목록은 `backends` 에 있다.
- 요약의 `scope` 는 `child_invocations` 다. 최상위 합계는 러너가 띄운 자식 호출뿐이고, 피처 전체 확인액은 `feature_total` 에 따로 있다(아래 "피처 확인액"). `main_orchestrator` 는 부모 원장에 이 피처의 행이 없으면 `unobserved` 그대로다.
- **부모 오케스트레이터(대화형 메인 세션) 사용량**: `.agent-work/parent-usage.jsonl`(usage.jsonl 과 분리된 append-only 원장, 행 = 부모 API 요청 하나). 러너가 락을 잡을 때 `CLAUDE_CODE_SESSION_ID` 를 `parent-sessions.jsonl` 에 적고, native dispatch·이어가기 기록의 세션과 함께 그 세션 전사를 읽기 전용으로 읽는다(프록시·추가 모델 호출 없음). 요청마다 자기 증거로만 피처에 귀속하고(아래 "귀속 증거") 여러 피처면 `shared`, 없으면 `unattributed`(피처 창 안에서만 보고)로 둔다. 비용은 Claude 가격표 기준 API 표준 요금 환산 추정치(구독 청구액 아님)이고 근거가 없으면 `unknown`(0 달러 아님)이다. 메시지 본문·도구 입출력은 저장하지 않는다.
  - 조회(모델, 락, 쓰기 없음): `feature-skill run --feature <id> --cost-report [--json]`. 임시 디렉터리의 사본 위에서 중단 때와 같은 수집과 요약을 돌려 보여 준다. finalize 로 worktree 를 정리한 피처는 archive 의 기록만 요약하고 전사는 다시 읽지 않는다. `--json` 의 `summary` 가 요약 전체다.
  - 수집, 분석, 비교: `feature-skill exec parent-usage.sh collect <worktree>`(그 worktree 안에서 실행하면 피처가 결속된 버전이 쓰인다) / `analyze [--worktree <dir>]... <transcript.jsonl>...`(offline, 예상 효과, 쓰기 없음) / `compare <a.json> <b.json>`(post-run-report = measured, analyze = expected, 값 없음 = unobserved).
  - 자동 수집 시점: 일반 중단(NEED_USER, NEED_DOCS, NATIVE_AGENT_REQUIRED, ENV_ERROR, 예기치 않은 종료)은 비용 요약을 쓰기 직전에, 완료와 완료 재조회는 사후 보고서를 만들기 전에 한 번씩 수집한다. 비용 예산 설정과 무관하다. 피처 예산을 설정했으면 새 유료 호출 직전의 예산 검사 때도 수집한다. 한 번의 수집은 부모 요청, native 호출의 재관측, Explore 순서로 하고 결과를 `usage-collection.json` 에 쓴다. 고정 대기나 상시 감시는 없다. `--cost-report`, 미리보기, 결정 기록, 계약 변경, 동결된 피처의 거부는 원장과 요약을 바꾸지 않는다.
  - 요약에 들어가는 범위: 그 시점까지 전사에 기록된 요청 중 이 피처에만 귀속된 것이다. `shared` 와 `unattributed_in_window` 는 금액에 넣지 않고 따로 적는다. 집계 뒤의 부모 요청(중단을 보고받은 뒤의 대화 등)은 이 피처의 귀속 근거가 있으면 다음 중단이나 완료 때 반영된다. 그 전에 보려면 `--cost-report` 로 조회한다.
  - 수집이 실패하거나 결속 세션의 전사를 온전히 읽지 못하면 이전에 확인한 금액을 유지하고 `main_orchestrator.status` 를 `partial` 로 적는다. 확인한 금액이 없으면 `unobserved` 다. 수집 실패는 `live.log` 에 경고 한 줄을 남기고 상태, 사유, 종료 코드는 바꾸지 않는다.
  - 실모델 비교는 같은 모델, effort, 정책, 계약, 작업 snapshot, 검사 환경에서 사용자 승인 뒤에만 한다. 이 도구는 절감률을 계산하지 않는다. 한계: 압축 호출 자체의 비용·Claude Code 가 전사에 남기지 않는 전달(UserPromptSubmit 출력 등)은 미관측이다.
- **비용 예산(선택)**: 프로젝트 설정 `config.sh` 의 `FEATURE_MAX_COST_USD`, `FEATURE_WARN_COST_USD`, `ROLE_MAX_COST_USD`, `ROLE_WARN_COST_USD`(역할은 `WORKER=10 REVIEWER=3` 같은 쌍), `COST_BUDGET_UNOBSERVED_POLICY`(`warn` 기본 / `stop`). 모두 비어 있으면 검사하지 않는다(종전 동작). 단위는 USD API 표준 요금 환산 추정치다: 피처 지출 = `usage.jsonl`(중복 묶음 뒤) reported + estimated + 부모 오케스트레이터 귀속 추정 + Explore 귀속 추정(검사 때 한 번 수집한 뒤의 `feature_total.confirmed_cost_usd`). 추정 불가 행에는 자식, 부모(귀속, 공유, 창 안 미귀속), Explore(귀속, 공유)의 금액 미확인 요청이 들어간다. 공유, 창 안 미귀속, 추정 불가 행, 미관측 세션, 이번 관측이 불완전한 부모 세션(원장에 행이 있어도 이번 수집이 전사를 읽지 못했거나·원장 요청이 지금 전사에 없거나·중간 줄이 손상됨)은 옆에 따로 보이고 0 달러로 세지 않는다. 역할 지출은 그 역할의 자식 호출뿐이다.
  - 검사 지점은 러너가 통제하는 새 유료 호출 직전 네 곳(legacy CLI 호출, native 요청 발행, App Server 새 turn)과 native dispatch 직전의 PreToolUse 재검사(요청에 실린 예산으로)뿐이다. 넘으면 요청·turn 을 만들기 전에 `NEED_USER COST_BUDGET_EXCEEDED`(정책 `stop` 이고 모르는 비용이 있으면 `COST_BUDGET_UNOBSERVED`)로 멈추고, PreToolUse 는 거부만 하고 요청을 PREPARED 로 둔다(예산을 올리거나 지우고 재실행하면 러너가 그 요청의 예산 기록만 새 값으로 바꿔 다시 안내한다). 경고 수준은 `[WARN] COST_BUDGET` 줄만 남긴다. 형식이 틀린 값은 유료 호출 전 ENV_ERROR 다.
  - 막지 않는 것: 이미 도는 역할·준비된 결과의 소비, 체크포인트, 진단, 검사(테스트, 린트, `--contract-impact`, `--cost-report`)·finalize. 예산 때문에 모델·effort 를 바꾸거나 새 세션, 재전송, 원복을 하지 않고, 재개, `--new-review-attempt`, 워커 세대 교체로 누적 지출이 초기화되지 않는다.
  - 한계: 통제 가능한 경계의 admission control 이며 hard cap 은 아니다. 진행 중인 자식 요청과 부모 세션 요청(러너 밖에서 과금)은 예산을 넘을 수 있다.
- 같은 묶음 지표에 `cache_write`(null 은 0), `num_turns_unobserved_invocations`(num_turns 가 null 인 행 수), `context_peak_max`(숫자 `context_peak` 의 최대), `context_compactions`(숫자 `context_compactions` 의 합), `compaction_pre_tokens_max` 가 있다. 뒤 셋은 해당 값이 하나도 없으면 0 이 아니라 `null` 이다. 묶음 `by_unit`(키 = `unit_id`, 없으면 `"none"`), `by_worker_generation`(키 = `worker_generation` 의 문자열, 없으면 `"none"`)이 더 있다.
- native Agent 행(`backend: claude_native`)의 컨텍스트 관측 필드: `context_peak`(그 호출 안 본 모델 호출 컨텍스트의 최대값, `context_last_turn` 은 마지막 호출), `context_compacted`(자동 압축이 있었는가)·`context_compactions`(압축 횟수)·`compaction_pre_tokens`(압축 직전 토큰의 최대값), `context_window_source`(항상 `null`, native 런타임은 창 크기를 노출하지 않아 `context_window` 도 `null`). 비용 관측이 `partial` 이어도 이 값들은 따로 남는다. WORKER 행에만 `unit_id`(unit 밖 워커 호출은 `null`), `worker_generation`(호출 시점 세션 세대)이 있다.

**변경 전후 비용 측정.** `usage.jsonl` 은 러너가 부른 child invocation(디자이너, 검증자, 워커, 리뷰어, 수정자)의 telemetry 만 담는다. interactive 오케스트레이터 세션 자체의 turn·cache read 는 여기에 없다. 그래서 두 층을 따로 비교한다.

- 상위 오케스트레이터: CodeBurn 에서 같은 피처 A/B 실행의 turns, calls, cache read, 비용을 본다(conventions 훅 변경의 효과는 이 층에만 나타난다).
- 하위 역할(child): 같은 피처를 돌린 두 `usage.jsonl` 에 아래를 적용해 대조한다(세션 분리·child 중복 주입 제거의 효과는 이 층에 나타난다).

성공 기준을 `cache_read` 단독 감소에 두지 않는다. 세션을 stage/attempt 로 나누면 새 세션마다 저장소를 다시 읽으므로 `cache_write`, `input_uncached` 가 늘 수 있다. 동일 피처 A/B 실행의 총비용(CodeBurn 상위 + `cost_usd` 하위)·invocations/calls, num_turns, cache_read, cache_write, input_uncached 를 함께 놓고 총비용이 줄었는지로 판단한다.

피처 worktree 안에서 실행한다. 첫 줄은 그 피처가 결속된 버전의 디렉터리를 찾는다.

```bash
skill_dir="$(feature-skill entry | sed -n 's/^skill_dir=//p')"
bash -c 'source "$1/scripts/lib/bootstrap.sh"; usage_summary .agent-work/usage.jsonl' _ "$skill_dir" \
  | jq '{invocations, num_turns_by_backend, cache_read, cache_write, input_uncached, cost_usd, duplicate_usage_rows, sessions: (.by_session|length), by_role}'
```

```bash
jq -s '{cost_usd: (map(.cost_usd // 0) | add), input_uncached: (map(.input_uncached // 0) | add),
        cache_read: (map(.cache_read // 0) | add), cache_write: (map(.cache_write // 0) | add), output: (map(.output // 0) | add)}' .agent-work/usage.jsonl
```

## 부모 세션 조기 압축(선택)

interactive 오케스트레이터 세션을 기본보다 일찍 압축하는 설정 경로다. 스킬은 설정을 바꾸지 않는다. 기본값은 그대로이고 어느 값이 최적인지 정하지 않는다.

- 후보: 현행 기본(설정 없음), `100000`, `150000`, `200000`, `300000`. `config.sh` 의 `ORCHESTRATOR_AUTO_COMPACT_WINDOW` 에 비교할 후보 하나를 적어 둘 수 있다(비어 있으면 기본 동작, 적용하지 않고 기록·검사에만 쓴다).
- 조회: `feature-skill exec compact-policy.sh status`: claude 버전, 이 명령을 띄운 프로세스의 `CLAUDE_CODE_AUTO_COMPACT_WINDOW`·`CLAUDE_AUTOCOMPACT_PCT_OVERRIDE`·`DISABLE_AUTO_COMPACT`·`DISABLE_COMPACT`(실행 중인 세션의 값이라는 증거가 아니다), 프로젝트 `.claude/settings.json`·`.claude/settings.local.json`·사용자 settings 의 `autoCompactWindow`·`autoCompactEnabled`·`env`.
- 검사: `feature-skill exec compact-policy.sh plan [<tokens>|default] [--model <id>]`: 정수 ≥ 100000 이고, 모델 창을 아는 경우(`claude-opus-5-5`·`claude-opus-5-6`·`claude-sonnet-5-5`·`claude-sonnet-5-6`·`claude-fable-5-2` = 1,000,000) 그 창 이하만 수용한다. 창을 모르는 모델은 상한을 "미확인" 으로 표시한다. `--model` 이 없으면 `CLAUDE_CODE_SESSION_ID` 전사의 마지막 부모 요청 모델을 쓴다.
- 새 세션에서 한 번만 시험할 때는 `CLAUDE_CODE_AUTO_COMPACT_WINDOW=200000 claude`로 시작한다. 다른 설정의 우선순위를 확인하려면 `feature-skill exec compact-policy.sh status`로 셸에 설정된 워커 교체 기준도 함께 확인한다. 워커 교체는 이 창과 독립적이다. [Claude Code 환경 변수](https://code.claude.com/docs/en/env-vars)와 [세션별 CLI 옵션](https://code.claude.com/docs/en/cli-reference)을 참조한다.
- 저장할 때는 프로젝트 `.claude/settings.local.json` 의 `{"env": {"CLAUDE_CODE_AUTO_COMPACT_WINDOW": "<tokens>"}}` 또는 세션에서 `/autocompact <tokens>`(사용자 모델별 설정에 저장, 전역 변경)를 사용한다. 지금 셸에 export 해도 이미 떠 있는 세션에는 적용되지 않는다.
- 우선순위(문서화된 순서): `CLAUDE_CODE_AUTO_COMPACT_WINDOW` 환경 변수 > `/autocompact` > `--autocompact` > `autoCompactWindow`. settings 의 `env` 블록은 세션 시작 때 환경 변수가 된다.
- 범위·한계: window 는 하위 에이전트에도 적용된다(부모 전용 제어가 아니다). 설정한 window 는 실제 압축 시점이나 엄격한 토큰 상한이 아니다. 실행 중인 세션이 새 값을 쓰는지는 그 세션의 `/autocompact` 로 확인하고, 효과는 `parent-usage.sh` 보고의 압축 횟수, thrashing, 압축 뒤 구간 비용으로 비교한다(실모델 비교는 사용자 승인 뒤).

## 부모에게 전달하는 러너 출력

대화형 Claude 부모 세션에서 정상인 설계·구현 초안 요청과 자동 재개가 설정된 PREPARED 결과는 러너가 `live.log`에 전체 출력을 저장한 뒤 부모에게 마지막 결과 블록 한 개를 전달한다. 도구가 오류로 처리할 수 있는 exit 3·42에서도 동작한다. 경고·거부, 모호한 블록, 다른 dispatch 줄, 64 KiB 초과 출력 및 자동 재개 러너는 원문 경로를 유지한다. 문서 안내의 offset·limit은 현재 설치의 제목 경계에서 계산하며 절을 찾지 못하면 파일 전체로 돌아간다.

전경 Agent의 다음 요청이 확정되면 같은 세션의 `PostToolUse`가 `additionalContext`로 기존 안내를 전달할 수 있다. 최대 16초만 기다린다. 비동기 알림은 같은 세대의 다음 요청에 실제 dispatch 시도가 확인되어야 생략된다. 역할 결과 수용과 실행 권한은 기존 러너와 훅이 계속 검사한다. [Claude Code의 PostToolUse 규칙](https://code.claude.com/docs/en/hooks#posttooluse)을 참조한다.

진단이 없는 정상 DONE에서만 승인 지문과 완료 기록을 대조한 뒤 `[DONE SUMMARY]`를 함께 보낸다. 원장은 유지된다. 조회가 불완전하거나 지문이 다르면 보고서에서 직접 확인한다. 이 경로들과 아래 Bash 출력 훅은 Claude Code 시작 전에 `FEATURE_TOOL_OUTPUT_COMPACT=0`으로 끌 수 있다.

### Bash 도구 출력 훅

러너는 매 종료의 마지막에 `[FEATURE-RESULT v1]` 블록(종료 코드, 상태, 사유, detail, `[SKILL REFERENCE]`/`[CONVENTIONS]` 줄, exit 42 의 dispatch, worktree, live.log 경로)을 낸다.
프로젝트의 `.claude/skills/feature/scripts/hooks/tool-output.sh` 를 `PostToolUse`(`"matcher": "Bash"`, 기존 PostToolUse 항목 뒤)로 등록하면(기본 `settings.json` 에 포함, 미등록이면 `feature-skill init` 이 `[WARN]` 과 항목을 출력)
그 Bash 호출의 모델이 보는 출력만 짧게 바꾼다. 이 파일은 위임 파일이고, 결과 블록의 피처가 결속된 버전의 훅이 실제로 판정한다. 명령 결과, 파일, 권한 승인, 종료 상태, 원장, native 결과 수용은 그대로다.

- 바꾸는 조건(전부): 도구가 Bash, 명령이 `feature-run.sh` 실행, foreground(`run_in_background`, `backgroundTaskId` 없음), 응답이 Bash 출력 모양(`stdout`·`stderr` 문자열, `interrupted`·`isImage` false), stdout 의 결과 블록이 정확히 하나, 실행 증거(블록이 `<worktree>/.agent-work/last-result.json` 을 `native-envelope.sh result` 로 그린 것과 같고, 그 파일의 `session_id` 가 훅 입력의 세션이며, 러너가 내용에 적은 `finished_at` 과 `run-state.json` 의 `updated_at` 이 모두 훅 입력 `duration_ms` 로 구한 호출 시간 안이고(`updated_at` 은 초 단위라 1초 여유), 그 러너 실행이 다른 호출에 먼저 묶이지 않았음. 파일 mtime 은 보지 않는다. `duration_ms` 가 없거나, `false && …` 처럼 건너뛴 구간·옛 로그의 블록·고쳐 쓴 옛 파일은 해당 없음),
  출력을 낼 수 있는 파이프라인이 모두 러너 파이프라인(`cd`, `export` 같은 출력 없는 명령과 러너 파이프라인 안의 `| tail` 같은 필터만 허용. `git status; 러너`, `러너 || echo …` 는 `MIXED_COMMAND`), 바꾼 표현이 원래 출력보다 작음(`NOT_SMALLER`),
  stdout·stderr 전체를 `<worktree>/.agent-work/tool-output/<tool_use_id>.txt` 에 저장하고 다시 읽은 sha256 이 일치. 하나라도 어긋나면 아무것도 출력하지 않아 Claude 는 원래 출력을 받는다. Agent, SendMessage, 다른 명령은 건드리지 않는다.
- 바뀐 stdout: 결과 블록 + 블록 밖의 `[SKILL REFERENCE]`, `[CONVENTIONS]`, `[WARN]`, `[ERROR]`, `[FAIL]`, `[STOP]`, dispatch, `[주의]`, 권한 거부 줄(원문 그대로) + 원문 경로, 크기, sha256. stderr 는 `FEATURE_TOOL_OUTPUT_MAX_BYTES`(기본 4000) 이하면 그대로, 넘으면 같은 기준의 필수 줄(비용 예산 `[WARN] COST_BUDGET`·`[STOP]` 등, 원문 그대로) + 원문 경로 한 줄.
  사용자 질문·선택지는 블록의 detail 과 run-state.json 에 그대로 있고, 그 밖의 진단이 필요하면 원문 파일을 읽는다.
- 기록: 판정마다 `.agent-work/tool-output.jsonl` 한 행(`tool_use_id`, `session_id`, `original_bytes`, `delivered_bytes`, `approx_tokens`(bytes/4 근사), `action` replaced|passthrough, `reason`, `raw_path`, `raw_sha256`)이 남는다. 출력 본문은 싣지 않는다. 결과 블록을 읽기 전에 거른 호출의 행은 프로젝트 쪽 `.agent-work` 에 남는다.
  줄어든 byte 는 표현 크기일 뿐 토큰·비용 절감이 아니다(원문 파일을 다시 읽으면 오히려 늘 수 있다. 부모 사용량 보고로 비교한다).
- 끄기: `FEATURE_TOOL_OUTPUT_COMPACT=0`(Claude Code 를 띄우는 환경에 둔다. 원출력 그대로, 기록 없음). 실제 설치 버전의 `updatedToolOutput` 지원·Bash 응답 모양은 스모크(fixture)로 증명되지 않으므로 설치 버전에서 러너 호출 하나의 표시 결과로 확인한다.


### 귀속 증거

부모 요청과 Explore 는 같은 규칙(`scripts/lib/usage-evidence.jq`)으로 피처에 귀속한다. 명령 문자열은 낱말로만 나눠 보고 평가하거나 실행하지 않는다.

- **러너 실행**: Bash 에서 실제로 실행되는 `feature-run.sh --feature <id>` 와 `feature-skill run --feature <id>`(절대 경로, 인용된 인자, `bash <스크립트>`, `bash -c` 본문 포함). 실행 디렉터리가 이 저장소의 worktree 안이어야 한다. 실행 디렉터리는 전사 레코드의 `cwd` 에서 시작해 앞선 `cd` 를 따라간다. 변수나 `~` 가 든 `cd` 뒤에는 알 수 없는 것으로 본다. `echo`, `grep` 인자나 heredoc 에 적힌 예시는 실행이 아니다.
- **러너 결과**: 그 실행의 `tool_use_id` 와 같은 결과를 바로 받은 요청 하나까지만 근거를 넘긴다. 시간이 가깝거나 세션, `cwd` 가 같다는 이유로는 넘기지 않는다.
- **경로**: Read, Edit, Write, NotebookEdit, Grep, Glob 의 경로와 Bash 파일 명령(`cat`, `ls`, `jq`, `cp` 등)의 피연산자, `bash`·`python`·`node` 의 스크립트 인자. 상대 경로는 실행 디렉터리 기준으로 풀어 절대 경로와 같게 본다. 검색어, `jq`·`sed` 프로그램, git 하위 명령의 인자(`git grep`, `git -C <경로>`)는 증거가 아니다.
- **전달된 봉투**: 훅 첨부, 작업 완료 알림, 이어가기 전달처럼 실제 전달 레코드에 있고 피처, worktree, 요청 id 가 모두 이 저장소의 기록과 맞는 `[FEATURE-ENVELOPE v1]` 헤더만 센다. `PostToolUse:Agent`의 `hook_additional_context`는 훅의 `toolUseID`까지 해당 피처의 dispatch 기록에 있어야 한다. 문서 예시, 사용자 인용, 도구 결과에 복사된 헤더는 세지 않는다.
- **native dispatch**: 피처의 요청 기록에 있는 dispatch `tool_use_id` 와 그 결과.
- **다른 저장소**: 이 저장소 밖의 절대 경로에 `<이름>-feature-<id>` 디렉터리가 있거나, 다른 저장소의 worktree 를 가리키는 전달 봉투거나, 이 저장소 밖에서 돌렸거나 이 저장소에 없는 피처 id 를 준 러너면 "다른 피처 증거"로 표시한다. 이 피처의 증거와 함께 있으면 `shared` 다. 다른 저장소의 파일은 읽지 않는다.

이미 원장에 있는 요청을 다시 관측해 판정이 달라지면 새 행을 덧붙이고, 읽을 때는 요청마다 마지막 행만 쓴다. 옛 행은 지우지 않으며 더하지도 않는다.

### Explore 사용량 (`explore-usage.jsonl`)

결속된 부모 세션이 `Agent` 도구로 직접 띄운 Explore 의 요청을 따로 적는다. 부모의 호출, 그 결과의 agent id, `subagents/agent-<id>.meta.json` 의 종류와 `toolUseId` 가 모두 맞는 전사만 연결한다.

- 행은 두 가지다. `row: agent` 는 호출 하나의 연결 결과(`linked`, `agent_id_missing`, `transcript_missing`, `id_conflict`, `child_excluded`, `unlinked`)와 귀속이고, `row: request` 는 API 요청 하나의 모델, 토큰, 금액이다. 금액은 `linked` 만 센다.
- 귀속은 Explore 자신의 증거로 정한다. 자신의 증거가 없으면 띄운 부모 요청이 어느 피처 것이든 `unattributed` 다. 증거가 있으면 부모 요청의 증거를 합쳐 여러 피처일 때 `shared` 로 둔다.
- 러너가 띄운 자식은 agent id 로 뺀다(`child_excluded`). 재관측으로 확인한 자식 요청(`child_recorded_requests`), 부모나 앞선 Explore 와 겹치는 요청(`duplicate_requests`)도 금액에서 빼고 수만 적는다. 세션이 다르면 id 가 같아도 다른 요청이다.
- 크기와 수정 시각이 그대로인 전사는 다시 열지 않는다. 전사가 잘리거나 사라져도 확인한 요청은 남고 `explore.status` 가 `partial` 이 된다.

### Claude 구간 요금

`claude_model_pricing` 의 요금은 단일(`flat`)과 구간(`tiered`)으로 나뉜다. `claude-haiku-5-5` 는 구간 요금이다. 근거는 platform.claude.com 의 가격 문서(2026-12-24 조회)이고 `pricing_basis` 는 `anthropic-api-standard-2026-12-24` 다.

| 프롬프트 길이 | 입력 | 캐시 읽기 | 캐시 쓰기 5분 | 캐시 쓰기 1시간 | 출력 |
|---|---|---|---|---|---|
| 100,000 토큰 이하 | 0.10 | 0.01 | 0.125 | 0.20 | 0.50 |
| 100,000 토큰 초과 | 0.50 | 0.05 | 0.625 | 1.00 | 2.50 |

단위는 USD / 1M 토큰이다. 프롬프트 길이는 요청 하나의 입력 + 캐시 읽기 + 캐시 쓰기이고, 요청마다 구간을 골라 환산한 뒤 더한다. 세션이나 호출의 합계로 구간을 고르지 않는다.

구간을 확정할 수 없으면 금액은 `unknown` 이고 토큰과 사유는 남는다. 본 모델 호출이 둘 이상 합쳐진 요청은 `PRICING_TIER_ITERATIONS_UNVERIFIED`, 구간 요금 모델로 돈 Advisor 는 `PRICING_TIER_ADVISOR_UNVERIFIED` 다. 요청별 내역이 없는 옛 캡처도 구간 요금 모델이면 `unknown` 이다. 가격표에 없는 모델과 날짜가 붙은 모델 id 는 추정하지 않는다.

### native 호출의 재관측

훅이 결과를 캡처한 뒤에 같은 Agent 의 요청이 전사에 더 적힐 수 있다. 다음 수집 때 그 요청의 인계 범위만 다시 읽어, 앞서 확인한 요청이 모두 있고 늘어났으면 `usage.jsonl` 에 같은 `invocation_id` 로 `observation_revision` 을 1 올린 행을 덧붙인다. 집계는 마지막 보정 행 하나만 쓴다.

- 같은 Agent 를 다시 쓴 다음 인계의 요청은 앞 호출에 합치지 않는다. 다음 인계가 시작돼 확정된 범위와, 크기와 수정 시각이 그대로인 전사는 다시 읽지 않는다.
- 전사가 없거나, 신원이 다르거나, 마지막 줄이 덜 적혔거나, 확인한 요청이 빠져 있으면 보정하지 않는다. 확인액은 그대로 두고 사유를 `native-agent/usage-reobservations.jsonl` 과 요약에 남긴다.
- 캡처, 보고, 인계, 승인 기록은 바꾸지 않고 워커를 다시 부르거나 결과를 다시 수용하지 않는다.

### 피처 확인액 (`feature_total`)

`usage_summary` 만 계산한다. 종료 로그, `--cost-report`, `post-run-report.json`, 비용 예산, Feature Watch 는 이 값을 옮겨 쓴다.

- `confirmed_cost_usd` = `child_confirmed_cost_usd`(자식 `combined_cost_usd_estimate`) + `parent_confirmed_cost_usd`(부모 귀속) + `explore_confirmed_cost_usd`(Explore 귀속). 각 항목에는 확인된 Advisor 금액이 들어 있다.
- 같은 세션의 같은 message id 는 자식, 부모, Explore 순으로 한 번만 센다. 자식의 message id 는 재관측 때 처음 기록되므로, 그 전의 요약에는 겹친 요청이 부모 쪽에 남아 있을 수 있다. 뺀 부모 요청 수는 `main_orchestrator.child_recorded` 다.
- `excluded` 에는 더하지 않은 부모 공유, 부모 창 안 미귀속, Explore 공유, Explore 미귀속의 요청 수와 금액, 부분별 금액 미확인 수, 미관측 부모 세션 수가 있다.
- `complete` 는 제외한 항목까지 포함해 금액 미확인 요청이 없고, 부분 관측, 미관측 결속 세션, 열린 재관측 사유가 없을 때만 `true` 다. 아니면 `incomplete_reasons` 에 `parent_shared_cost_unknown` 같은 사유 코드가 있다.
- `feature_total` 이나 `explore` 가 없는 요약은 이 기능 전의 요약이다. 0건으로 읽지 않고 미집계로 본다.

### 지원 범위

- 보정과 재귀속은 러너가 기록을 쓸 수 있는 피처에서 전사가 남아 있을 때만 된다. 옛 버전으로 돌린 피처도 worktree 와 전사가 남아 있고 새 버전으로 실행하면 다음 수집 때 다시 판정한다. 피처는 처음 시작한 버전에 결속되므로 버전 전환은 따로 해야 한다.
- 전사가 사라진 요청은 마지막 판정과 금액을 유지한다. 전사가 사라진 뒤에는 Explore 나 늦은 요청을 새로 찾을 수 없다.
- finalize archive 는 다시 수집하지 않고 보존된 기록의 값만 보여 준다. 동결된 피처의 일반 거부, 미리보기, Feature Watch 도 원장과 요약을 바꾸지 않는다.

### Claude Advisor가 섞인 요청

네이티브 훅은 인계 뒤 요청 ID별 마지막 기록의 모델과 숫자 필드만 캡처한다. `usage.iterations`의 `message` 합은 최상위 토큰과 비교하고, `advisor_message`는 같은 모델이더라도 별도 호출로 센다. 최상위 캐시 분해가 불완전하면 합과 각 TTL 내역을 검증한 본 모델 세부 항목에서만 복구한다. 모순되거나 가격표가 없는 항목은 미확인 사유로 남긴다.

새 자식 원장의 `usage_breakdown`에는 본 요청 수, Advisor 수, 알려진 부분의 금액, 모델별 집계, 미확인 구성 요소 수와 사유가 있다. `estimated_cost_usd`는 알려진 부분의 합이며 청구액이 아니다. 예산에는 알려진 금액을 한 번만 더하고, 일부가 미확인이면 기존 warn/stop 정책을 적용한다. 집계는 같은 호출의 토큰·금액 누락을 별도 호출로 세지 않는다. 모델별 통계의 호출 수는 그 모델이 포함된 호출 수이므로, 여러 모델을 쓴 실행에서는 모델별 호출 수를 더해 전체 호출 수를 구할 수 없다. 기존 원장과 상세 배열이 없는 캡처는 종전 규칙으로 읽는다.
