# /feature 파이프라인 함정과 절차

다른 references/*.md 에 없는 함정·절차만 모은다. 한 줄 = 조건 + 행동. 값(임계치·버전·모델)은 적지 않고 `config.sh`·`runtime.sh` 를 보게 한다. 새 항목은 알맞은 절 끝에 한 줄로 덧붙이고, 맞는 절이 없으면 절을 새로 만든다.

## 1. 훅과 1회용 플래그

- 1회용 플래그(`ALLOW_COMMIT`·`ALLOW_PUSH`·`ALLOW_DELETE`·`ALLOW_RESTORE`·`ALLOW_REAL_LLM_REGRESSION`)는 사용자 지시를 직접 받은 오케스트레이터만 만든다. 플래그 생성과 그것을 쓰는 명령은 따로 실행한다.
- 분류기가 플래그 생성이나 사용을 막으면 사용자 허락을 받은 뒤 한 번만 다시 시도한다. 다른 경로로 우회하지 않는다.
- `pre_bash_guard.sh` 는 Bash 명령 문자열을 그대로 패턴 매칭한다. 삭제·원복·커밋 관련 문자열이 heredoc·주석·프롬프트 본문에 있어도 막힌다.
- 그런 문자열이 든 스크립트나 프롬프트는 Write 도구로 파일에 쓰고 `bash 파일` 로 실행하며, 메모리·문서 글도 Bash 본문이 아니라 Edit·Write 로 쓴다. 문자열을 쪼개 패턴을 피하지 않는다(가드 우회로 거부된다).
- 지울 기존 파일이 있으면 훅을 풀거나 러너를 멈추지 말고, 그 파일을 feature-scope 와 마지막 unit 범위에 넣어 워커가 "대체되어 지울 파일" 주석 한 줄로 비우게 한다. 삭제 명령은 finalize 뒤 사용자에게 준다.
- 커밋 승인(`ALLOW_COMMIT`)은 푸시를 허용하지 않는다. 사용자가 푸시를 따로 지시했을 때만 `ALLOW_PUSH` 를 만들고, 한 명령에 둘이 있으면 두 플래그가 모두 있어야 통과하며 모든 가드 검사를 통과한 뒤에만 함께 소모된다.
- 커밋을 수정자에게 위임하는 것은 러너 인계용 native 수정자가 아니라 오케스트레이터가 `claude -p` 로 따로 띄우는 세션이다. 위임할 때는 오케스트레이터 명령 문자열에 커밋 리터럴을 넣지 말고 "커밋한다"고 지시하며, "단계별 별도 Bash 호출·커밋은 단독 호출 1회·중괄호 확장 금지"를 명시한다. `--allowedTools` 는 가변 인자라 뒤 프롬프트를 삼키므로 그 뒤에 `--output-format text` 를 두고 `< /dev/null` 을 붙인다.
- 커밋·푸시 플래그는 이 프로젝트 저장소(같은 git common dir — 피처 worktree 포함) 것이다. 커밋·푸시가 든 명령은 `[cd 경로 &&] git … [&& git …]` 형태만 받는다(메시지는 따옴표나 `"$(cat <<'EOF' … EOF)"`). 가드는 작업 경로·맨 앞 `cd`·`git -C` 로 대상 저장소를 정해 다르면 플래그를 남긴 채 막고, 형태 밖(`;`·`||`·`if`·서브셸·`pushd`·`bash -c`·다른 명령 연결)이나 변수·명령 치환이 든 경로·`--git-dir`·`GIT_DIR` 는 대상을 확정할 수 없다며 막는다. 셸 문법 해석을 넓히지 않는다. 다른 저장소의 커밋·푸시는 사용자에게 그 저장소에서 직접 실행할 명령을 주고, 이 저장소가 대상이면 경로를 그대로 적은 단독 명령으로 다시 실행한다. 막힌 뒤 남은 플래그는 지우는 명령을 사용자에게 준다.
- 수정자가 범위 밖에 scratch 파일이나 `sed -i -E` 백업(`<파일>-E`)을 남기면 `SCOPE_VIOLATION` 이다. 본 파일과 diff 로 부산물인지 확인하고 삭제는 사용자에게 맡긴다. 원장 `decisions.jsonl` 은 러너가 수정자 disposition 을 DISPOSITION 으로 덧붙이므로 append 전에 다시 읽는다.
- `SCOPE_VIOLATION`·`FOREIGN_WORKTREE_CHANGE` 는 자동 원복·stash·reset 으로 풀지 않는다. 변경이 누구 것인지 git 이 알려 주지 않으므로 사용자가 결정한다.
- 가드 동작을 바꾸면 `tests/smoke-bash-guard.sh`(커밋·푸시·저장소 결속·삭제·원복·플래그 소모)와 `tests/install-smoke.sh` 의 훅 항목(설치본의 삭제·대기 가드, codex `worker_guard.sh`)으로 회귀를 확인한다.

## 2. 설정과 설치

- `config.sh` 는 사용자 편집 파일이라 `install.sh` 가 덮어쓰지 않는다. 헬퍼나 판정 로직은 `config.sh` 가 아니라 `scripts/` 나 브리지에 둔다. 그래야 기존 설치가 업데이트만으로 받는다.
- 새 설정을 도입할 때 미설정 설치와 진행 중 피처가 종전 동작을 유지하게 한다. 기본값이 필요하면 소스 템플릿에 두고 "줄이 없으면 옛 방식" 호환 장치를 되살리지 않는다.
- 역할 라우터의 빈 값 대체는 native·app_server 이다. legacy 는 명시할 때만 쓰고, 원장의 backend 필드 없음 해석은 옛 기록 해석이라 별개다.
- 스크립트에서 `"$CLAUDE_BIN"`·`"$CODEX_BIN"` 을 직접 부르지 않는다. 역할 호출 헬퍼를 거치고, 새 역할·플래그는 두 CLI 분기를 함께 추가한다.
- 설치 확인은 설정된 역할의 CLI 만 본다(`require_role_bins`).
- 새 러너 reason 은 `exit-states-resume.md` 에 그 reason 이 든 절 제목을 둔다. 없으면 install-smoke 가 실패한다.
- 쉘 문자열에서 `$VAR` 바로 뒤에 한글이 오면 `${VAR}` 로 쓴다. zsh 에서 `$T:path` 는 수식어로 깨지므로 `"${T}:path"` 로 쓴다.
- macOS bash 3.2 에는 `mapfile` 이 없고, 인자 없는 `eslint --fix` 는 저장소 전체를 고친다.
- `config.sh` 는 `BASH_SOURCE` 를 쓰므로 zsh 에서 직접 source 하지 말고 `bash -c '...'` 로 감싼다.
- 러너는 전역 설치본이 아니라 프로젝트 사본(`<저장소>/.claude/skills/feature/scripts/feature-run.sh`)으로 돌린다. 전역본은 `TEST_CMD`·`LINT_CMD` 가 `CHANGE_ME` 인 템플릿이라 고치지 않는다.
- 모델·effort·라운드 값은 `config.sh` 가 단일 출처라 메모리·문서에 적지 않는다. 모델 id 철자(점과 하이픈)가 틀리면 API 404 로 `ENV_ERROR` 가 난다.
- DONE 알림 변수 `NTFY_*` 는 비대화형 zsh 가 읽는 `~/.zshenv` 에 둔다. 알림이 안 오면 러너 로그의 "완료 알림 미설정" 줄과 `zsh -c` 로 변수 유무만 보고 값은 쓰지 않는다.
- 오케스트레이터가 반드시 읽어야 하는 안내는 stdout 본문이 아니라 `[SKILL REFERENCE]` 한 줄의 경로와 Read 지시로 준다. 본문 전달은 보장되지 않는다.
- 컨벤션이 워커에 안 닿았다는 보고를 받으면 워커 주입을 의심하기 전에 오케스트레이터 세션의 도구 호출 기록부터 본다.
- 커밋이 하나도 없는 저장소는 러너가 HEAD 없음으로 worktree 생성을 거부한다(exit 1). 사용자에게 빈 초기 커밋 여부를 묻고, 커밋 가드 플래그는 사용자 허락 뒤에 만든다.
- `~/.claude/settings.json` 에 `advisorModel` 이 있으면 agent 정의의 `tools:` 허용 목록과 상관없이 native Agent 도 advisor 를 부른다. 그래서 정의 템플릿에 `disallowedTools: advisor` 를 둔다. 자식 전사에 `advisor_message` 가 보이면 이 금지가 빠진 것이다.

## 3. 스킬 문서 크기

- `tests/install-smoke.sh` 의 진입 문서·참조 문서 항목이 SKILL.md 총 크기와 references 한 줄 길이를 강제한다. 한도 값은 그 파일을 본다.
- 새 절차·reason 은 SKILL.md 가 아니라 references 에 쓴다. 긴 문단은 문장 경계에서 줄을 나누고, 표의 한 행에 긴 설명을 넣지 않는다.
- SKILL.md 를 고쳐야 하면 같은 양을 줄이는 편집과 함께 하고, 사용자에게 먼저 묻는다.
- 공용 스킬의 회귀 사례·주석·문서에는 사용자 프로젝트의 도메인명·클래스명을 쓰지 않고 가상의 중립 예제를 쓴다.

## 4. 계약·지문·체크포인트

- 워커 프롬프트 템플릿이나 워커 스키마를 고치면 워커 계약 지문이 바뀌어 진행 중 피처가 `WORKER_SESSION_MISMATCH`, 대기 중 native 요청이 `NATIVE_STALE_REQUEST` 로 멈춘다. 사용자가 요구한 경우가 아니면 건드리지 않는다.
- 체크포인트 필드는 덧붙이기만 하고 체크포인트 버전은 올리지 않는다. 진행 중 피처의 체크포인트가 그대로 읽혀야 한다.
- 검증자·리뷰어의 프롬프트·스키마·루프 검사를 바꾸면 `runtime.sh` 의 해당 계약 버전을 올리고, 회귀 fixture 의 `prev-review.json` 등 schema_version 도 같이 맞춘다. 안 맞으면 Round 2 사례가 실패한다.
- 워커 진입 뒤 scope·units 를 바꾸면 impl 재합의를 부르므로, 바꿔야 하면 남은 unit 전부를 한 번에 훑어 재합의 한 번으로 묶고 다시 돌 unit 비용을 먼저 알린다.
- 모든 unit 완료 뒤 계약을 바꿀 때는 projection(`implementation-units.json`)을 고치지 않고, 옛 unit 레코드를 유지한다는 scope=impl USER_DECISION 을 처음부터 사용자 확인 후 함께 append 한다. 안 그러면 `UNIT_CHECKPOINT_CHAIN_STALE` 이나 impl 검증자 DEADLOCK 이 난다.
- native 워커·수정자가 도는 동안 프로젝트 스킬 사본을 재설치하지 않는다(`NATIVE_STALE_REQUEST` 로 결과가 버려진다). 걸리면 범위 경로의 `git diff <pre_tree>` 패치를 `.agent-work/notes/` 에 보관하고, 허락 뒤 `ALLOW_RESTORE` 를 따로 만들어 범위 파일만 `git restore --source=<pre_tree> --worktree --` 한 뒤 러너가 준 `discard` 로 재실행한다.
- 검증자가 경미한 사안(규약·표현·공백)을 blocking 으로 올리면 blocking 기준(보안, 데이터 손상·유실, 구현 불가한 계약 모순, 명세 요구 누락)을 근거로 REJECT 한다. 반복되면 프롬프트를 강화하되 계약 버전 규칙을 따른다. 남발은 라운드 초과 교착과 불필요한 사용자 에스컬레이션을 만든다.
- 선택 기능(빠른 검사·unit 검사 등)은 피처 진행 중에 켜거나 끄지 않는다. 설정 여부가 워커 세션 지문에 들어가 다음 호출이 멈춘다.
- 검사·검증 게이트에는 성공 캐시를 두지 않고, 워커 프롬프트 템플릿과 `done.json` 형식은 바꾸지 않는다.
- review-gap 워커 결과 재사용은 git tree 비교가 아니라 `doc-gap-resume.json` 의 worker_run 기록으로 판정한다. 식별이 불확실하면 `WORKER_OUTCOME_UNCERTAIN` 으로 멈추고 자동 재호출하지 않는다.
- 읽기 전용 역할의 `-o` 결과 출처를 파일 해시·mtime 으로 추정하지 않는다. 호출 전용 임시 `-o` 를 쓰고 쓸 수 있을 때만 정식 위치로 옮긴다.
- 함수를 `if recheck` 처럼 조건으로 부르면 그 호출 트리에서 `set -e` 가 꺼진다. 항상 0 을 돌려주는 검사는 일반 문장으로 부른다.
- 사용자 결정으로 goal 의 요구 일부를 빼거나 대체하면, 첫 설계 실행 전에 초안의 `request.amendments`(대체하는 원 요구·범위·유지되는 것 — `supersedes`·`excluded_subjects`)를 scope=design 결정과 함께 쓴다. 해석을 REQ 문장에만 적으면 설계 검증자가 막는다.
- 구현 문서의 근거 인용은 저장소 루트 기준 경로(`.claude/skills/feature/scripts/…:L…`)로 적는다. 스킬 디렉터리 기준(`scripts/…`)으로 쓰면 검증자 전 검사가 `IMPL_DOCS_MISSING` 으로 돌려보낸다.
- 테스트 결정에 "기존 기대값은 이 목록일 때만 바꾼다"를 둘 때는 REQUIRED 결정(문구·동작·적용 backend)이 깨는 기존 단언까지 목록에 미리 넣는다. 빠지면 워커가 맞게 구현하고도 `UNDECIDED` 로 멈춘다.
- 워커 gap 답을 approach 에 동기화할 때는 그 unit closure 에만 있는 DEC 에 적는다. 완료 unit 도 closure 로 가진 공용 레코드(공용 DEC·TST 등)를 고치면 그 unit 들이 다시 돈다. 고친 뒤 `--contract-impact` 요약의 재실행 unit 을 확인한다.
- 정본의 request 절·원장은 디자이너 요청의 입력 지문이다. 디자이너가 끝난 뒤 바꾸면 그 결과는 수용되지 않으므로 사용자 승인 뒤 discard 하고 재실행한다(상위 입력이 바뀌어 검증자 Round 1 부터 다시 돈다).
- 모든 unit 이 끝난 뒤의 리뷰 gap(`REVIEW_DOC_GAP`) 답은 완료 unit 이 참조하는 approach 절에 gap 태그를 달아 고쳐도 그 unit 들이 다시 돈다. gap 태그를 단 새 approach 절로 더하고 `--contract-impact` 요약이 "워커 재실행 unit 없음"인지 확인한다.
- 그렇게 더한 DEC 가 완료 unit closure 에 들어가면 그 unit 의 완료는 gap 해결 지문(`resolved_impl_fingerprint`)이 현재 impl 합의 지문과 같을 때만 유효하다(`unit_contract_drift_covered`). 그 뒤 impl 계약을 조금이라도 바꾸면(그 DEC 문구 손질 포함) 그 unit 이 stale, 뒤 unit 은 `UNIT_CHECKPOINT_CHAIN_STALE` 이다. 리뷰 gap DEC 는 다시 고칠 일 없는 문구로 쓰고, 그 뒤 리뷰 교착의 CONTRACT_CHANGE 는 그 unit 부터 재실행하는 비용으로 알린다.
- 워커 gap 답을 기다리는 동안 사용자가 worktree 파일을 지우면(워커가 못 지우는 부산물 정리 포함) `DOC_GAP_SOURCE_CHANGED` 다. 변경을 유지하려면 사용자 승인 뒤 `doc-gap-resume.json` 을 archive 로 옮겨야 하고 impl 재합의가 한 번 돈다. 삭제가 답인 gap 은 질문할 때 이 비용을 함께 알린다.
- 처리되지 않은 native 워커 요청이 남은 채 재합의가 필요한 계약 변경을 수용시키면 러너는 `NATIVE_PENDING_CONTRACT_STALE` 로 멈춘다(요청 dispatch·재합의 0회). 계약 변경 전에 남은 요청이 있는지 보고, 멈췄으면 `exit-states-resume.md` 의 같은 절대로 사용자 결정 뒤 그 요청을 `discard` 하고 재실행한다.
- `--contract-impact` 의 앞부분 판정은 정본+원장 기준이고, 놓아 둔 초안의 영향(완료 unit 재실행 포함)은 끝의 "미수용 초안 기준" 절이 보인다. 초안을 고친 뒤에는 그 절로 확인하고 closure 를 손으로 대조하지 않는다.
- 새 결정은 아직 안 끝난 unit 이 소유한 IMP 에만 건다. 완료 unit closure 에는 DEC 참조 사슬로 다른 unit 의 IMP 까지 들어가 있어, 그 IMP 나 그것을 다루는 DEC 를 고치면 완료 unit 이 다시 돈다. 경로를 더해야 하면 남은 unit 전용 새 IMP 를 만든다.
- 초안을 미리 검사할 때는 `feature-run.sh [--feature <id>] --contract-impact` 를 쓴다. 끝의 "미수용 초안 기준" 이 실제 수용과 같은 함수·같은 입력(기준선 tree·DOC_GAP base·gap key)으로 수용 여부와 영향을 보인다(정본·초안·state 불변, 모델 0회). `feature-contract check`·`ownership` 을 직접 부르면 그 입력을 빠뜨려 미리 검사와 수용의 판정이 갈린다.
- gap 체크포인트가 `WORKER_PENDING` 으로 고정된 뒤 같은 문제로 계약을 더 고치면 `DOC_GAP_SCOPE_EXCEEDED` 다. 명시 재시작(사용자 허락 뒤 `doc-gap-resume.json` archive 이동)을 하면 적용된 범위 확장 경로가 projection 에서 빠져 `SCOPE_MANIFEST_CHANGED` 로 멈추고, 사유의 `[원인 후보]` 가 빠진 경로를 보인다. 유지하려면 그 경로를 남은 unit 전용 IMP 의 changes 로 정본에 옮긴다.

## 5. 러너 사본과 셀프 호스팅

- 스킬 저장소 자신을 /feature 로 고칠 때는 전역 설치본과 전역 config 를 바꾸지 않고 러너 사본(`../feature-skill-runner-<sha>`)으로 돌린다.
- 러너 사본(git archive)에는 Rust 런타임(`.claude/skills/feature/bin/`, git 무시)이 없어 러너가 G0 에서 `RUNTIME_ARTIFACT_INVALID` 로 멈춘다. 사본을 만든 뒤 사본의 `rust/` 에서 `cargo build --locked --release` 를 하고(cargo·rustc 가 PATH 에 있어야 한다) `bash -c 'source "$1/.claude/skills/feature/scripts/lib/runtime-artifact.sh" && runtime_artifact_stage_build "$1/rust" "$1/.claude/skills/feature/bin"' _ <사본>` 으로 스테이징한다. 이미 검증된 런타임(`tests/run-smokes.sh` 가 스테이징한 bin/)이 같은 소스에서 나왔으면 같은 방식으로 `runtime_artifact_copy <그 bin> <사본>/.claude/skills/feature/bin` 을 불러 복사해도 된다. 이 모듈은 bash 전용이다 — zsh 에서 직접 source 하면 실행 파일 목록이 나뉘지 않아 실패한다.
- 러너 사본의 TEST 래퍼는 러너가 부르는 환경 그대로 시험한다. 래퍼에서 `FEATURE_PROJECT_ROOT` 와 `CLAUDE_PID` 를 unset 한다. 4101f03 까지의 사본은 native 자동 재개 러너가 호출 스택의 임시 대입(`RUN_TAG`·`NATIVE_WORKER_SITE`·`TEST_LOG`·`WORKER_CALL_REASON`)과 `FEATURE_NATIVE_DEFER_PRINT`·`FEATURE_LIVE_TEE`·`FEATURE_CONTINUATION_*` 를 verify 에 물려주므로 래퍼에서 그것도 unset 한다.
- 기준선 점검 때 `FEATURE_PROJECT_ROOT` 를 미끼 git 저장소로 export 해 미끼가 비어 있는지 본다.
- 러너 사본이나 worktree 의 `UNIT_CHECK_CMD` 등 이 세션이 만든 검사 설정은 실행 전에 실제 변경 유형과 대조해 미리 맞춘다.
- 러너 사본은 git 저장소가 아니라서 사본의 `native-agent-bridge.sh discard`·`redispatch` 가 worktree 를 찾지 못한다. 피처 worktree 루트에서 `FEATURE_PROJECT_ROOT=<피처 worktree>` 를 붙여 실행한다.
- 워커 진입 뒤의 게이트(실행 시작 design·impl, 합의)와 초안 수용은 `worker-baseline.tree` 가 있으면 그 tree 로 근거 줄을 본다. 워커가 근거 파일을 비워도 `EVIDENCE_LINE_RANGE` 로 막히지 않아야 한다. 지금 코드로 만든 러너 사본에는 이 처리가 들어 있다. 그 전(Rust 런타임 이전, e596faf 등) 사본으로 이미 도는 피처만 같은 결함이 있고, 두 함수만 고쳐서는 부족하므로 진행 중 피처는 그 사본을 패치하지 말고 사용자에게 알린 뒤 새 사본으로 재개할지 정한다.

## 6. 스모크와 회귀 테스트

- 가짜 CLI 스모크는 임시 config 에서 `REVIEWER_CLI`·`FIXER_CLI`·`WORKER_CLI`·`VALIDATOR_CLI` 를 가짜 종류에 맞게 고정하고, 쓰지 않는 CLI 의 `*_BIN` 은 실패하는 스텁으로 막는다. 모델 이름이 바뀌어도 실호출이 되지 않게 한다.
- 가짜 실행기는 `--tools`·`--sandbox` 같은 플래그가 아니라 스키마 키(`blocking_issues`·`issues`·`context_updates`·`unit_id`)로 역할을 판별한다.
- native 경로를 타는 스모크는 `CLAUDE_PID` 를 unset 한다. 안 하면 세션 안에서 돌릴 때 방금 만든 임시 정의가 등록 증거 게이트에 걸린다.
- Claude Code 전사·훅 입력을 흉내 내는 fixture 는 실제 전사에서 모양을 먼저 확인한다. 부모 전사는 같은 `message.id` 의 assistant 레코드마다 content 블록이 하나씩이고, 한 요청에 tool_use 가 여럿일 수 있다. 구현의 가정을 기대값으로 굳힌 fixture 는 결함을 정답으로 고정한다.
- 스모크는 `NTFY_*` 환경을 물려받지 않게 한다. `tests/run-smokes.sh` 가 이미 제거하므로 새 스모크를 직접 돌릴 때도 같은 방식으로 실행한다.
- 저장소 사본에서 회귀 스크립트를 돌리는 스모크는 `tests/regression.config.sh` 를 비워 고정한다. 회귀 설정 변경이 `CHANGE_ME` 거부나 가짜 CLI 고정을 우회하지 않는지 먼저 본다.
- 유료 실모델 회귀는 사용자 승인 뒤 `ALLOW_REAL_LLM_REGRESSION` 으로만 돌린다. 프롬프트·스키마를 고친 뒤에는 회귀가 필요하다고 보고하고 명령만 알려 준다.
- 실모델 회귀가 깨지면 이슈별로 문서 줄 근거를 들어 검증자 과잉(OVERREACH)·fixture 이관(FIXTURE_MIGRATION)·둘 다(BOTH)로 분류한 뒤 고친다. fixture 이관은 원래 쟁점을 그대로 둔다.
- 픽스처·expected·프롬프트는 회귀 결과에 맞춰 느슨하게 고치지 않는다. 바꾸는 것은 계약 변경이라 사용자 결정이다.
- 회귀 하네스의 로그는 대상 저장소 밖에 쓴다. 안에 쓰면 읽기 전용 위반으로 전부 무효가 된다.
- 회귀의 `-j N` 풀은 첫 사례를 단독으로 먼저 돌린다. 병렬을 너무 올리지 않는다(상한은 `tests/regression-pool.sh`).
- 워커 회귀 사례는 unit 1개·작은 diff·문서에 기대 힌트 없음이어야 하고, 계약 DEC `evidence` 줄 범위가 base 의 실제 줄과 맞아야 한다.

## 7. 백그라운드 작업과 알림

- 백그라운드 작업 완료 알림을 내 답변에 직접 쓰지 않는다(위조 금지). native 결과 준비는 알림이 아니라 요청 state 가 정하고, 재개는 러너의 감시자가 한다(`references/native-agent.md` "자동 재개").
- 러너는 Bash 도구 타임아웃을 넘기므로 `nohup` 으로 띄우고 Monitor 로 `run-state.json` 을 본다. macOS 에는 `setsid`·`timeout` 이 없다(러너를 `timeout` 으로 감싸면 exit 127 로 실행조차 안 된다).
- 결과는 `summary.txt`·`*.status`·프로세스 목록 같은 1차 자료로만 판정한다.
- 종료 대기는 scratchpad 의 스크립트 파일로 돌린다. 인라인 `pgrep -f`·`pkill -f` 는 자기 셸 래퍼의 명령줄과 겹친다. 그래서 대기는 끝나지 않고 pkill 은 자기 셸을 죽인다. `pre_bash_guard.sh` 가 Claude 세션(오케스트레이터·native·claude 워커)의 Bash 명령 안의 `-f`·`--full` 형태를 막는다. codex 워커의 `worker_guard.sh` 에는 이 규칙이 없다.
- native 워커가 끝나지 않는 백그라운드 명령을 남기면 Claude Code 는 그 Agent 의 다음 `SubagentHandback` 을 거부한다. 그러면 다음 요청에서 워커가 평문으로만 답하고 러너는 `NATIVE_REPORT_UNUSABLE`(ENV_ERROR)로 멈춘다. 워커 전사에서 종결 알림이 없는 백그라운드 task 를 찾는다. 부작용 없는 대기 루프면 TERM 으로 끊고, 그 Agent 의 finished 알림을 받은 뒤 같은 명령으로 재실행한다.
- 러너를 백그라운드로 돌릴 때 정체 진단이 필요하면 `bash <skill_dir>/scripts/runner-watch.sh <피처 worktree> [--stall-sec N] [--also <경로>]` 를 Monitor/백그라운드로 함께 띄운다(진단 도구다 — native 자동 재개는 이것 없이 동작한다). `.agent-work`(archive 제외)와 `--also` 경로가 `--stall-sec`(기본 1200) 넘게 안 바뀌면 `[RUNNER-WATCH] STALL` 한 줄과 러너·자손의 CPU·경과 시간을 낸다. 진행이 다시 보이면 `RESUMED`, 러너가 끝나면(exit 42 포함) run-state 상태를 담은 `END` 를 내고 끝난다. 러너보다 먼저 띄워도 pid 기록 전에 끝나지 않는다(시작 대기 `--startup-sec`, 기본 60 → 없으면 `START_TIMEOUT` exit 3). 스모크 하나가 멈추면 러너는 끝나지 않아 알림이 오지 않는다.
- STALL 은 실패 확정이 아니다(긴 테스트일 수 있다). 감시자는 신호를 보내지 않으므로, STALL 출력의 프로세스 줄로 걸린 자식을 확인해 사용자에게 보고하고, 사용자가 중단을 정하면 러너와 그 자손 전체를 TERM 한 뒤 같은 명령으로 재실행한다. 걸린 테스트 프로세스만 죽이지 않는다 — 러너가 INCONCLUSIVE 로 멈춘다(수정 턴은 없지만 결과가 불명).
- `SendMessage` 로 재개한 Agent 의 완료 알림은 쉬고 있는 세션을 깨우지 않고 다음 사용자 메시지에 붙어 올 수 있다(4시간대 공백 두 번 관찰). 그래서 결과 뒤 재개는 알림이 아니라 러너가 exit 42 전에 띄우는 감시자가 소유하고, 결과는 `asyncRewake` 훅과 다음 입력 알림이 전달한다. 이 경로가 멈추면 `[FEATURE-CONTINUATION]` 의 envelope(`[FEATURE-ENVELOPE v1]`)이 사유(`SUPERVISOR_LOST`·`NATIVE_WAIT_TIMEOUT` 등)와 진단 꼬리를 알린다 — 대기 스크립트를 따로 띄우지 않는다.
- `FEATURE_NATIVE_CONTINUATION=manual` 은 이 감시자와 깨우기를 함께 끈다. 그때 Agent 완료 알림을 기다리면 사용자가 말을 걸 때까지 멈춘다(orch-cost 에서 2회). dispatch 와 같은 응답에서 요청 state 가 `RESULT_READY` 가 되면 같은 명령을 재실행하는 대기 스크립트를 Bash 백그라운드로 띄운다 — 백그라운드 Bash 의 종료는 세션을 다시 부른다.

## 8. 산출물 전달

- 외부 리뷰용 `*.patch` 는 수정할 때마다 같은 턴에 다시 만든다. 실제 index 를 건드리지 않게 임시 index 로 만든다.
- 절차: `.git/index` 를 scratchpad 로 복사 → `GIT_INDEX_FILE=<사본> git add -A -- . ':!*.patch' ':!*.DS_Store'` → `GIT_INDEX_FILE=<사본> git diff --cached HEAD > <patch>` → `git apply --check -R` 로 확인.
- 어느 patch 가 현재 작업 것인지는 추정이므로 새 작업이면 파일명을 사용자에게 확인한다.

## 9. 구현 문서와 worker 환경

- 원본 작업 트리에 포맷 실패 파일이 있으면 구현 문서 전에 worktree 에서 포맷 검사를 돌려 실패 파일을 "포맷만" 항목으로 범위와 해당 unit 에 미리 넣는다. 워커가 고치면 `SCOPE_VIOLATION` 이다.
- 빠른 검사(`FAST_CHECK_CMD`)는 바뀐 줄이 아니라 바뀐 파일 전체를 검사하고 기준선 예외가 없다. feature-scope 초안이 나오면 문서 확정 전에 범위의 기존 파일에 돌려 옛 위반을 확인하고, 있으면 allowlist·전부 수정·검사 끄기 중 사용자가 고르게 한다. 고친다면 호출부 파일도 같은 검사로 연쇄 위반을 보고, 문서에 적는 새 이름도 검사 규칙에 맞춘다.
- 공용 타입에 필수 필드를 더하면 worktree 에서 임시로 넣고 컴파일러(`tsc --noEmit` 등)로 깨지는 파일을 모두 모아 범위에 넣는다. grep 은 보조다.
- unit 이 문구·상수·출력 형식을 바꾸고 `targeted_test` 가 스모크 전체를 돌리면, 그 값을 grep·비교하는 다른 테스트를 문서 확정 전에 모아 그 unit 범위에 넣는다. 바꿀 문자열·상수 이름으로 tests 를 검색하고, 형식이 바뀌면(pretty → compact JSON 등) 공백에 기대는 단언도 찾는다. 빠뜨리면 unit 마다 범위 밖 단언 때문에 `UNDECIDED` → 범위 확장 왕복이 생긴다(한 피처에서 7회 났다).
- unit 순서는 "이 unit 이 끝났을 때 앞 unit 결과만으로 동작이 완결되는가"로 점검한다.
- 계약의 implementation 절에 메서드 설명 주석을 지시하지 않는다.
- 워커는 DELEGATED 를 할 일 목록으로 읽고 금지 문구는 가장 보수적으로 직역한다. DELEGATED 에는 결과가 같은 선택(자료구조·이름)만 두고 최적화·헬퍼·프리필터는 REQUIRED 로 못 박거나 명시적으로 금지하며, 금지에는 "대신 이렇게"를 병기한다.
- 참조 코드는 줄 번호가 아니라 "이 클래스의 분할 구조를 따른다" 같은 구조 단위로 지정하고, 알고리즘성 코드는 리뷰어 체크에 "더 단순한 통상 해법 존재 여부"를 넣는다.
- unit 의 `targeted_test` 에는 테스트·타입 검사뿐 아니라 그 unit 범위 파일의 lint(경고 0)를 넣는다. 안 넣으면 lint 실패가 최종 verify 에서만 드러나 재시도가 소진된다.
- `targeted_test` 는 생성 스크립트로 만들고, `set -o pipefail` 아래에서는 `cmd | grep` 대신 `out=$(cmd); grep … <<<"$out"` 로 받으며 출력을 `head` 로 끊지 않는다(EPIPE). 필요할 때 만드는 파일은 `[ -e ]` 로 거른 배열만 도구에 넘긴다.
- 게이트를 만든 뒤 `bash -n` 으로 문법을 보고, 현재 코드에서 한 unit 게이트를 돌려 기대대로 실패하는지 확인한다.
- 새 worktree 에는 gitignore 대상(의존성 폴더·가상환경·테스트 입력·`.env`·로컬 설정 파일)이 없다. 생성 직후 워커 전에 원본에서 복사하거나 설치한다(`git ls-files --others --ignored --exclude-standard` 목록 기준, Python 은 `uv sync`). 빠뜨리면 targeted_test 가 exit 127 이나 컨텍스트 실패로 죽어 워커가 `UNDECIDED` 로 멈추거나, 워커가 심볼릭 링크를 만들어 `SCOPE_VIOLATION` 이 된다. `UNIT_CHECK_CMD` 가 있으면 첫 unit 워커가 DONE 한 뒤 `UNIT_CHECK_ERROR`(UNEXPECTED_EXIT, 린터 모듈 없음)로 먼저 멈춘다 — 설치 뒤 재실행하면 워커 재호출 없이 검사부터 다시 돈다. 복사한 ignored 파일은 지문과 범위에 잡히지 않는다.
- goal.md 에 "먼저 커밋한 뒤 시작"이 있어도 묻지 않고 snapshot 위에서 시작한다. 단 러너는 기준선 이후 diff 전체를 작업분으로 보므로 워커 진입 뒤 사용자가 다른 파일을 편집하면 `OUT_OF_SCOPE` 로 잡혀 수정자가 파일을 지울 수 있다. 편집 중임을 알게 되면 즉시 멈추고 사용자에게 알린다.
- 워커의 `.claude/` 아래 쓰기는 권한 모드가 정한다(auto 모드는 분류기 판정 — orch-cost 의 native 워커·수정자가 `.claude/hooks/*`·`.claude/settings.json`·`.claude/skills/feature/**` 를 고쳤다). 거부되면 워커가 `UNDECIDED` 로 멈춘다. 그때 그 경로의 산출물은 scope 에서 빼고 오케스트레이터가 원본에 두며, worktree 에 파일을 더하면 `DOC_GAP_SOURCE_CHANGED` 가 난다.
- verify 가 대량 실패하면 먼저 테스트 결과 파일의 root cause 를 본다. 환경 원인이면 러너와 그 자식 프로세스만 TERM 하고 같은 명령으로 재실행한다(재개는 자동).
- 복구용 diff 는 `reviews/impl-attempt-NN/fix-diff-round-NN.patch` 이고 `git apply -R` 로 역적용한다. 워커가 남긴 범위 밖 변경은 되돌리지 말고 보고한다.
- codex 검증 turn 이 `max_output_tokens` 로 `TURN_FAILED` 가 나면 final_answer 의 공백 퇴화를 의심한다. `codex-app-server.sh status` 와 jsonl 앞부분을 읽고, 깨지기 전에 쓴 이슈가 실제 문서 실수면 직접 확인해 고친 뒤 AskUserQuestion 허락을 받아 한 번만 재실행한다.
- `LINT_CMD` 가 저장소 전체를 검사하면 `.claude/`·`.codex/` 의 스킬 파일이 실패한다. 문서 작성 전에 worktree 에서 `LINT_CMD` 를 돌려 실패 파일을 보고, 린터 ignore 설정 변경을 첫 unit 범위에 넣는다.
- 테스트가 프레임워크의 자동 파일 생성(예: 스키마 변경을 마이그레이션 파일로 저장하는 기능)을 일으키는지 구현 문서 단계에서 확인해 테스트 하네스 인자로 끈다. 늦게 발견하면 워커가 못 지우는 부산물이 범위 안에 남아 gap 과 `DOC_GAP_SOURCE_CHANGED` 로 번진다.
- 승인 시안이 있는 UI 는 approach 에 요소 사이 간격을 빠짐없이 적는다. 상태에 따라 나타나는 요소(실패 문구 등)와 그 아래 줄의 관계가 비어 있으면, 리뷰어는 세로 띠만 보고 "겹침"으로 판정하고 수정자는 시안 배치를 바꿔 승인까지 간다. 리뷰 중 이런 수정이 나오면 DONE 뒤 실제 화면을 찍어 시안과 비교해 사용자에게 묻는다.
- 결과 파일을 만드는 스크립트 unit 의 `targeted_test` 는 파일이 비어 있지 않은지만 보지 말고 알려진 값 하나 이상(예: 시나리오별 호출 수가 0 이 아님)을 단언한다. 존재만 보면 수정자가 실행하지 않고 고친 집계 결함이 최종 검증까지 통과한다.
- 기준 구현과의 parity 를 요구하는 계약은 그 구현의 실제 동작을 실행해 확인한 뒤 쓴다. 확인 안 한 서술(예: "JS 는 이 입력을 U+FFFD 로 쓴다")이 REQUIRED 결정에 들어가면 리뷰가 attempt 마다 같은 이슈를 다시 낸다.
- REQUIRED 결정에 "모두 예산 안에 끝내고 join 한다" 같은 절대 문구를 쓸 때는 사용자 공간에서 보장할 수 없는 경우(커널 안에서 막힌 write 등)를 예외로 함께 적는다. 빠지면 FIX 로 닫을 수 없는 리뷰 이슈가 교착까지 간다.
- 두 런타임 출력을 비교하는 parity 스모크에서 fake 서버가 응답 직후 이벤트를 바로 보내면, 읽기 덩어리 차이 때문에 부하가 클 때만 결과가 갈린다(실패 사례가 매번 다르다). 사례 목록이 아니라 스위치 하나로 모든 사례의 응답–이벤트 경계를 고정하고, 단독 재실행 통과를 근거로 삼지 않는다.

## 10. finalize 와 동시 피처

- DONE 뒤 worktree 를 고치면 승인 지문이 stale 이라 finalize 가 거부된다. 사용자 승인 뒤 `--reapprove` 로 재승인한다(유료). 실측은 DONE 전에 하고, DONE 뒤 사소한 수정도 승인 상태 그대로 `--finalize` 한 뒤 원본 작업 트리에서 고친다. 커밋 때 `feature_finalized_source_current` 가 stale 로 나오는 이유를 함께 알린다.
- 설계가 DONE 뒤 finalize 전 실측을 정했으면 worktree 를 건드리지 않고 사본에서 잰다. 기준선은 `git archive <bootstrap tree>`, 수정 후는 worktree 를 `.git`·의존성 폴더·`.agent-work` 를 빼고 rsync 한다. 측정 전후 worktree 의 `git status --porcelain` 과 `git diff` 해시가 같은지 보고, 결과는 `.agent-work/notes.md` 에 적는다.
- 같은 저장소에 다른 피처 worktree 가 진행 중이면 finalize 질문에 반영 순서와 feature-scope.json 범위 겹침을 함께 묻는다.
- finalize 충돌은 먼저 `git merge-tree --write-tree --name-only --merge-base=B O F` 로 충돌 파일을 본다. 순수 포맷 충돌이면 도구로 재현해 `cmp` 로 확인한 뒤 충돌 파일만 B 로 바꾸고 `--finalize` 를 실행한다.
- 다른 세션의 실제 UI 변경과 충돌하면 원본의 최신을 살리고 피처 로직만 얹는다. 합친 최종본을 scratchpad 에서 `git merge-file` 로 먼저 만들어 원본을 B 로 둔 시간을 줄이고, 타입 검사·테스트가 못 잡는 입력 경로 겹침(모달이 막아야 할 키·휠·포인터)은 코드로 읽어 확인한다.
- 충돌 해소는 세 번으로 나눈다: 백업과 B 쓰기, `--finalize` 단독, 결과가 F 와 같은지 `cmp` 뒤 해소본 쓰기.
- 같은 피처 finalize 가 다른 세션의 미커밋 변경과 인접 줄에서 충돌하면(`FINALIZE_CONFLICT`) 사용자 승인 하에 수동 반영한다. 최신 O 로 `git merge-tree` 를 다시 계산하고, 파일마다 현재 내용이 B 와 같은지 사전 검사한 뒤 쓰고, 다른 세션 파일 불변을 확인하며, archive 에 `manual-apply.json` 을 남긴다.
