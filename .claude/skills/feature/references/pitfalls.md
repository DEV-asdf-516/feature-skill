# /feature 파이프라인 함정과 절차

다른 references/*.md 에 없는 함정·절차만 모은다. 한 줄 = 조건 + 행동. 값(임계치·버전·모델)은 적지 않고 `config.sh`·`runtime.sh` 를 보게 한다. 새 항목은 알맞은 절 끝에 한 줄로 덧붙이고, 맞는 절이 없으면 절을 새로 만든다.

## 1. 훅과 1회용 플래그

- 1회용 플래그(`ALLOW_COMMIT`·`ALLOW_PUSH`·`ALLOW_DELETE`·`ALLOW_RESTORE`·`ALLOW_REAL_LLM_REGRESSION`)는 사용자 지시를 직접 받은 오케스트레이터만 만든다. 플래그 생성과 그것을 쓰는 명령은 따로 실행한다.
- 분류기가 플래그 생성이나 사용을 막으면 사용자 허락을 받은 뒤 한 번만 다시 시도한다. 다른 경로로 우회하지 않는다.
- `pre_bash_guard.sh` 는 Bash 명령 문자열을 그대로 패턴 매칭한다. 삭제·원복·커밋 관련 문자열이 heredoc·주석·프롬프트 본문에 있어도 막힌다.
- 그런 문자열이 든 스크립트나 프롬프트는 Write 도구로 파일에 쓰고 `bash 파일` 로 실행하며, 메모리·문서 글도 Bash 본문이 아니라 Edit·Write 로 쓴다. 문자열을 쪼개 패턴을 피하지 않는다. 가드는 쪼갠 문자열을 알아채지 못하지만 그것은 가드 우회다.
- 커밋 승인(`ALLOW_COMMIT`)은 푸시를 허용하지 않는다. 사용자가 푸시를 따로 지시했을 때만 `ALLOW_PUSH` 를 만들고, 한 명령에 둘이 있으면 두 플래그가 모두 있어야 통과하며 모든 가드 검사를 통과한 뒤에만 함께 소모된다.
- 커밋을 수정자에게 위임하는 것은 러너 인계용 native 수정자가 아니라 오케스트레이터가 `claude -p` 로 따로 띄우는 세션이다. 위임할 때는 오케스트레이터 명령 문자열에 커밋 리터럴을 넣지 말고 "커밋한다"고 지시하며, "단계별 별도 Bash 호출·커밋은 단독 호출 1회·중괄호 확장 금지"를 명시한다. `--allowedTools` 는 가변 인자라 뒤 프롬프트를 삼키므로 그 뒤에 `--output-format text` 를 두고 `< /dev/null` 을 붙인다.
- 커밋·푸시 플래그는 이 프로젝트 저장소(같은 git common dir — 피처 worktree 포함) 것이다. 커밋·푸시가 든 명령은 `[cd 경로 &&] git … [&& git …]` 형태만 받는다(메시지는 따옴표나 `"$(cat <<'EOF' … EOF)"`). 가드는 작업 경로·맨 앞 `cd`·`git -C` 로 대상 저장소를 정해 다르면 플래그를 남긴 채 막고, 형태 밖(`;`·`||`·`if`·서브셸·`pushd`·`bash -c`·다른 명령 연결)이나 변수·명령 치환이 든 경로·`--git-dir`·`GIT_DIR` 는 대상을 확정할 수 없다며 막는다. 셸 문법 해석을 넓히지 않는다. 다른 저장소의 커밋·푸시는 사용자에게 그 저장소에서 직접 실행할 명령을 주고, 이 저장소가 대상이면 경로를 그대로 적은 단독 명령으로 다시 실행한다. 막힌 뒤 남은 플래그는 지우는 명령을 사용자에게 준다.
- linked worktree(`.claude/worktrees/<이름>`)에서 커밋할 때도 플래그는 메인 체크아웃의 `.claude/` 에 만든다. worktree 의 `.claude/` 에 만든 플래그는 가드가 읽지도 소모하지도 않고 남으니, 잘못 만들었으면 지우는 명령을 사용자에게 준다. 계약 변경 승인(`ALLOW_CONTRACT_CHANGE`)만 두 곳에서 읽는다: 가드는 메인 체크아웃의 `.claude/`, 러너는 자기가 시작된 트리의 `.claude/`. worktree 세션에서 적용하거나 gap 을 닫을 때는 승인받은 같은 대상을 두 곳에 모두 쓴다.
- 수정자가 범위 밖에 scratch 파일이나 `sed -i -E` 백업(`<파일>-E`)을 남기면 `SCOPE_VIOLATION` 이다. 본 파일과 diff 로 부산물인지 확인하고 삭제는 사용자에게 맡긴다.
- 확정 계약의 새 결정은 `PARENT_QUESTION` 등록·답 후보·영향 계획으로 처리한다. 원장을 직접 append하지 않는다.
- 가드 동작을 바꾸면 `tests/smoke-bash-guard.sh`(커밋·푸시·저장소 결속·삭제·원복·플래그 소모)와 `tests/install-smoke.sh` 의 훅 항목(프로젝트에 둔 삭제·대기 가드, codex `worker_guard.sh`)으로 회귀를 확인한다.
- 파일 삭제가 필요하면 `impl-docs.md` 의 "파일 삭제가 필요할 때", 계약 변경 승인·gap 닫기·답 기록·끝난 피처는 `exit-states-resume.md` 의 `CONTRACT_CHANGE_*`·`CHECKPOINT_MISSING`·`UNDECIDED` 절을 본다.
- `pre_bash_guard.sh` 의 계약 변경 승인 가드도 명령 문자열을 그대로 본다. `rg -- '--contract-change-apply' README.md` 처럼 옵션 이름을 찾기만 하는 명령도 대상 없는 적용으로 막힌다. 실행 경로(러너·launcher·`feature-skill exec`)로 좁히면 우회로가 생기므로 넓게 막는다 — 옵션 이름 검색은 `rg -- 'contract-change-apply'` 처럼 앞의 `--` 를 빼고 한다.
- 프로젝트의 `.claude/hooks/pre_bash_guard.sh` 는 프로젝트 소유 파일이라 업데이트가 바꾸지 않는다. settings.json 의 matcher 만 맞추면 이전 훅이 그대로 돈다. `feature-skill status` 가 능력 표식(`# feature-skill-capability: …`)이 없는 훅을 불일치로 알리고, `feature-skill init` 은 배포본 그대로였던 이전 훅만 갱신한다(고친 훅은 병합 안내만). 링크인 훅 파일과 `.claude/hooks` 가 링크를 지나 프로젝트 밖(공유 폴더)을 가리키는 훅은 init 이 만들거나 바꾸지 않는다 — status 안내대로 직접 병합한다. 존재·실행 권한 검사는 배포본에 능력 표식이 있는 훅만 한다.
- 승인된 계약 변경이 lock 을 재확정하면(RELOCK_PROJECTION) 그 전·후 manifest 지문이 `contract-change/applied/<계획 ID>/manifests-rebase.json` 에 남고, 범위 확장 사슬 검사는 그 기록을 따라 앞 확장의 승인 지문과 새 체크포인트를 잇는다. 이 기록이나 `applied.jsonl` 의 그 줄을 지우면 확장이 붙은 답이 거부된다. 확장이 걸린 unit 의 id 를 바꾸거나 없애는 변경은 계획(초안)과 디자이너 candidate 판정이 `SCOPE_EXTENSION_UNATTRIBUTED` 로 수용 전에 막는다. 두 lock 이 보관된 재확정 창에서도 확장 귀속은 lock 유무와 무관하게 검사한다. 승인 하나에 여러 unit 이 들어 있으면 승계가 승인 단위라 같은 승인의 다른 완료 unit 확장까지 잃기 때문이다. id 변경 승계는 지원하지 않으니 id 를 유지하고 범위만 바꾼다.
- 워커·수정자의 삭제·원복 금지를 바꾸거나 더할 때는 프롬프트 문구가 아니라 `pre_bash_guard.sh` 와 codex `worker_guard.sh` 에 둔다. 비대화형 세션의 삭제는 조용히 일어나고, git 은 같은 작업 트리의 변경이 누구 것인지 기록하지 않는다.

## 2. 설정과 설치

- 프로젝트 설정 `config.sh` 는 사용자 편집 파일이라 어떤 관리 명령도 고치지 않는다(`init` 은 없을 때만 만든다). 헬퍼나 판정 로직은 `config.sh` 가 아니라 `scripts/` 나 브리지에 둔다. 그래야 모든 프로젝트의 새 피처가 `feature-skill update` 한 번으로 받는다.
- 새 설정을 도입할 때 그 줄이 없는 프로젝트 설정으로도 종전 동작을 유지하게 한다. 기본값이 필요하면 `scripts/lib/config-defaults.sh` 와 소스 템플릿에 함께 두고(줄이 없다는 사실에 이미 뜻이 있는 설정은 기본값 목록에 넣지 않는다), 필수 설정은 그 파일의 필수 이름 목록에도 더한다. "줄이 없으면 옛 방식" 호환 장치를 되살리지 않는다.
- 역할 라우터의 빈 값 대체는 native·app_server 이다. legacy 는 명시할 때만 쓰고, 원장의 backend 필드 없음 해석은 옛 기록 해석이라 별개다.
- 스크립트에서 `"$CLAUDE_BIN"`·`"$CODEX_BIN"` 을 직접 부르지 않는다. 역할 호출 헬퍼를 거치고, 새 역할·플래그는 두 CLI 분기를 함께 추가한다.
- 설치 확인은 설정된 역할의 CLI 만 본다(`require_role_bins`).
- 새 러너 reason 은 `exit-states-resume.md` 에 그 reason 이 든 절 제목을 둔다. 없으면 `tests/smoke-prompt-docs-contract.sh` 가 실패한다.
- 쉘 문자열에서 `$VAR` 바로 뒤에 한글이 오면 `${VAR}` 로 쓴다. zsh 에서 `$T:path` 는 수식어로 깨지므로 `"${T}:path"` 로 쓴다.
- macOS bash 3.2 에는 `mapfile` 이 없고, 인자 없는 `eslint --fix` 는 저장소 전체를 고친다.
- 로더(`scripts/lib/bootstrap.sh`)는 `BASH_SOURCE` 로 자기 위치를 찾아 bash 에서만 돈다. zsh 에서 직접 source 하지 말고 `bash -c '...'` 로 감싼다.
- 러너는 피처가 결속된 버전의 것으로 돌린다: `feature-skill entry` 가 준 `<skill_dir>` 의 스크립트나 `feature-skill run`. `current` 링크 경로로 부르지 않는다(거부된다). 이관이 보류된 프로젝트는 종전대로 그 프로젝트 사본의 러너를 쓴다.
- 설치된 버전 디렉터리(`~/.local/share/feature-skill/versions/…`)의 파일을 고치지 않는다. 한 글자만 달라도 그 버전에 결속된 모든 프로젝트의 피처가 `RUNTIME_VERSION_INVALID` 로 멈춘다. 런타임을 고치려면 소스 저장소의 `main` 에 커밋하고 `feature-skill update` 를 실행한다(커밋하지 않은 변경은 설치되지 않는다).
- 버전에 새 파일을 더할 때 직접 실행하는 파일이면 `scripts/lib/release.sh` 의 권한 규칙에, 단독 명령이면 `scripts/feature-skill.sh` 의 exec 목록에, 프로젝트에 두는 템플릿이면 `lib/manage/project.sh` 의 목록에도 넣는다. 빠지면 읽기 전용으로 설치되거나 명령이 거부된다.
- 피처 진행 중에 런타임을 업데이트해도 그 피처는 바뀌지 않는다. 고친 런타임이 꼭 필요한 멈춘 피처만 사용자 승인 뒤 `feature-skill rebind --feature <id>` 로 옮긴다(`exit-states-resume.md` 의 `RUNTIME_BINDING_MISMATCH` 절). `runtime.json` 을 고치지 않는다. `--new` 도 결속을 유지한다.
- `FEATURE_SKILL_HOME` 을 쓰면 터미널뿐 아니라 Claude Code 를 띄우는 환경에도 있어야 한다. 훅이 다른 저장소를 보면 dispatch 가 거부된다.
- 모델·effort·라운드 값은 `config.sh` 가 단일 출처라 메모리·문서에 적지 않는다. 모델 id 철자(점과 하이픈)가 틀리면 API 404 로 `ENV_ERROR` 가 난다.
- DONE 알림 변수 `NTFY_*` 는 비대화형 zsh 가 읽는 `~/.zshenv` 에 둔다. 알림이 안 오면 러너 로그의 "완료 알림 미설정" 줄과 `zsh -c` 로 변수 유무만 보고 값은 쓰지 않는다.
- 오케스트레이터가 반드시 읽어야 하는 안내는 stdout 본문이 아니라 `[SKILL REFERENCE]` 한 줄의 경로와 Read 지시로 준다. 본문 전달은 보장되지 않는다.
- 컨벤션이 워커에 안 닿았다는 보고를 받으면 워커 주입을 의심하기 전에 오케스트레이터 세션의 도구 호출 기록부터 본다.
- 커밋이 하나도 없는 저장소는 러너가 HEAD 없음으로 worktree 생성을 거부한다(exit 1). 사용자에게 빈 초기 커밋 여부를 묻고, 커밋 가드 플래그는 사용자 허락 뒤에 만든다.
- `~/.claude/settings.json` 에 `advisorModel` 이 있으면 agent 정의의 `tools:` 허용 목록과 상관없이 native Agent 도 advisor 를 부른다. 그래서 정의 템플릿에 `disallowedTools: advisor` 를 둔다. 자식 전사에 `advisor_message` 가 보이면 이 금지가 빠진 것이다.
- 데스크톱 앱이 `.claude/worktrees/<이름>` worktree 로 세션을 열면 gitignore 된 `.claude/`(agents·hooks·skills)를 세션 시작과 같은 초에 복사한다. macOS 에서는 정밀 시각(마이크로초·나노초)으로 비교하므로 복사가 프로세스 시작보다 확실히 앞서면 첫 실행이 재시작 없이 진행한다. 재시작은 detail 이 실제 중단 사유(`시작 후 수정`, `정밀도 부족`, 이번 실행이 만들거나 고침, 시각 판독 실패)를 보일 때만 요청한다. 초 단위 규칙만 쓰는 환경에서는 같은 초의 복사가 `정밀도 부족` 으로 멈춘다(모델 호출 0회). 그 세션의 Agent 목록에 `feature-*` 가 보여도 게이트는 그것으로 통과하지 않으니, 멈췄으면 초안 수용까지 끝낸 뒤 세션 재시작을 한 번에 요청한다.

## 3. 스킬 문서 크기

- `tests/smoke-prompt-docs-contract.sh` 의 진입 문서·참조 문서 항목이 SKILL.md 총 크기와 references 한 줄 길이를 강제한다. 한도 값은 그 파일을 본다.
- 새 절차·reason 은 SKILL.md 가 아니라 references 에 쓴다. 긴 문단은 문장 경계에서 줄을 나누고, 표의 한 행에 긴 설명을 넣지 않는다.
- SKILL.md 를 고쳐야 하면 같은 양을 줄이는 편집과 함께 하고, 사용자에게 먼저 묻는다.
- 공용 스킬의 프롬프트·코드에는 특정 프로젝트의 규칙을 넣지 않는다. 회귀 사례·주석·문서에는 사용자 프로젝트의 도메인명·클래스명 대신 가상의 중립 예제를 쓰고, 컨벤션 회귀 사례는 사례의 `base/conventions.md` 에 넣되 문서·코드에 정답 힌트를 적지 않는다.

## 4. 계약·지문·체크포인트

- 워커 진입 뒤 impl 재합의가 필요한 범위·unit 변경은 남은 unit 전체에서 필요한 변경을 모아 한 번에 계획하고, `--contract-impact` 로 재실행 영향을 확인해 사용자 결정을 받는다.
- 프로젝트 사본이나 러너 사본으로 도는 피처에서는 native 워커·수정자가 도는 동안 사본의 파일을 바꾸지 않는다(`NATIVE_STALE_REQUEST` 로 결과가 버려진다. 공용 버전은 바뀌지 않으므로 `feature-skill update` 는 언제 해도 된다). 걸리면 범위 경로의 `git diff <pre_tree>` 패치를 `.agent-work/notes/` 에 보관하고, 허락 뒤 `ALLOW_RESTORE` 를 따로 만들어 범위 파일만 `git restore --source=<pre_tree> --worktree --` 한 뒤 러너가 준 `discard` 로 재실행한다.
- 검증자가 local 표현·단순 문구 차이만 blocking 으로 올리면 현재 검증자 계약과 근거로 REJECT 한다. 지적을 줄이려고 피처 문서를 늘리지 않는다. 명시적 material convention 위반이나 구현 불가한 계약 모순을 경미한 표현 차이로 처리하지 않는다.
- 선택 기능(빠른 검사·unit 검사 등)은 피처 진행 중에 켜거나 끄지 않는다. 설정 여부가 워커 세션 지문에 들어가 다음 호출이 멈춘다.
- 읽기 전용 역할의 `-o` 결과 출처를 파일 해시·mtime 으로 추정하지 않는다. 호출 전용 임시 `-o` 를 쓰고 쓸 수 있을 때만 정식 위치로 옮긴다.
- 함수를 `if recheck` 처럼 조건으로 부르면 그 호출 트리에서 `set -e` 가 꺼진다. 항상 0 을 돌려주는 검사는 일반 문장으로 부른다.
- 사용자 결정으로 goal 의 요구 일부를 빼거나 대체하면, 첫 설계 실행 전에 초안의 `request.amendments`(대체하는 원 요구·범위·유지되는 것 — `supersedes`·`excluded_subjects`)를 scope=design 결정과 함께 쓴다. 해석을 REQ 문장에만 적으면 설계 검증자가 막는다.
- 근거 경로·줄 범위(`start_line`·`end_line`)와 gitignore 제외 규칙은 `impl-docs.md` 의 evidence 규칙을 따른다. 셀프 호스팅 시 스킬 내부 파일도 저장소 상대 경로 `.claude/skills/feature/scripts/…` 로 인용한다.
- 테스트 결정에 "기존 기대값은 이 목록일 때만 바꾼다"를 둘 때는 REQUIRED 결정(문구·동작·적용 backend)이 깨는 기존 단언까지 목록에 미리 넣는다. 빠지면 워커가 맞게 구현하고도 `UNDECIDED` 로 멈춘다.
- 모든 unit 이 끝난 뒤의 리뷰 gap(`REVIEW_DOC_GAP`) 답은 완료 unit 이 참조하는 approach 절에 gap 태그를 달아 고쳐도 그 unit 들이 다시 돈다. gap 태그를 단 새 approach 절로 더하고 `--contract-impact` 요약이 "워커 재실행 unit 없음"인지 확인한다.
- 그렇게 더한 DEC 가 완료 unit closure 에 들어가면 그 unit 의 완료는 gap 해결 지문(`resolved_impl_fingerprint`)이 현재 impl 합의 지문과 같을 때만 유효하다(`unit_contract_drift_covered`). 그 뒤 impl 계약을 조금이라도 바꾸면(그 DEC 문구 손질 포함) 그 unit 이 stale, 뒤 unit 은 `UNIT_CHECKPOINT_CHAIN_STALE` 이다. 리뷰 gap DEC 는 다시 고칠 일 없는 문구로 쓰고, 그 뒤 리뷰 교착의 CONTRACT_CHANGE 는 그 unit 부터 재실행하는 비용으로 알린다.
- 뒤 unit 이 같은 파일을 고쳤다는 이유만으로 사슬 복구가 멈추지 않는다. 계보가 이어지면 검사만, 이어지지 않으면 그 unit 만 다시 돈다. 이 경우에 "보존할 수 없음"으로 멈추면 이전 런타임에 결속된 피처다 — 취소·재개를 반복하지 말고 재결속한다.
- 복구 세대가 같은 정지만 되풀이하면 `--contract-impact --json` 의 `verdict` 부터 본다. `REPLAN_REQUIRED` 는 재실행이나 취소로 풀리지 않는다. 후속 계획이나 해제 계획의 ID 를 승인받아야 한다. `RETRY_CHECK` 는 반대로 새 승인이 필요 없다.
- `NATIVE_PENDING_CONTRACT_STALE` 로 이미 멈췄으면(새 요청 dispatch·재합의 0회) `exit-states-resume.md` 의 같은 절대로 사용자 결정 뒤 남은 요청을 `discard` 하고 재실행한다.
- 이 피처가 고칠 문서는 `SPEC_DOCUMENT` 출처로 쓰지 않는다. 초안 수용이 `CHANGE_REQUEST_SOURCE` 로 알리면 `impl-docs.md` 대로 출처를 분리하거나 그 문서 수정을 finalize 뒤로 미룬다.
- 초안의 수용 여부와 영향은 `feature-run.sh --feature <id> --contract-impact` 의 마지막 "미수용 초안 기준" 절에서 확인한다. `feature-contract check`·`ownership` 을 따로 부르면 러너가 사용하는 기준선·gap 입력이 빠져 판정이 달라질 수 있다.
- 계약 버전 규칙은 `pipeline-contracts.md`, 결정의 참조 확산은 `impl-docs.md` 4번, 답을 기다리는 동안 바뀐 소스는 `exit-states-resume.md` 의 `DOC_GAP_SOURCE_CHANGED` 절을 본다.
- DOC_GAP 재시작: gap 체크포인트가 `WORKER_PENDING` 으로 고정된 뒤 계약을 더 고치면 `DOC_GAP_SCOPE_EXCEEDED` 다. 다시 시작하려면 사용자 승인 뒤 `--supersede-doc-gap` 으로 닫는다. 확장이 적용된 체크포인트 파일을 옮겼다면 먼저 `CHECKPOINT_MISSING` 으로 멈추니 그 파일을 되돌린다. `SCOPE_MANIFEST_CHANGED` 의 `[원인 후보]` 가 빠진 확장 경로를 보이면 그 경로를 남은 unit 전용 IMP 의 changes 로 정본에 옮긴다.
- 합의 정책 에스컬레이션(`ASK_USER`)의 답이 일부 unit 에만 걸리면, 일반 실행 전에 그 unit 을 사용자에게 확인받아 그 unit 레코드의 `user_decision_refs` 로 묶는다. 검증자 요구를 기각한 답도 같다.
  완료된 unit 이 있으면 `--record-decision` 이 출력하는 다음 단계에도 이 절차가 나온다. 묶지 않고 돌리면 그 결정이 전역 입력이 되어 완료 unit 전부가 `UNIT_CONTRACT_IMPACT_REQUIRED` 로 멈춘다. 이미 멈췄으면 계약을 다시 고치지 말고(Round 1 부터 재합의한다) 영향 확정을 받는다.
- 모든 unit 이 끝나고 리뷰 수정이나 손 수정이 들어간 뒤에 계약 변경으로 새 unit 을 붙이기 전에, 마지막 unit 의 워커 컨텍스트(`usage.jsonl` 의 `context_peak`)가 세션 교체 기준을 넘었는지 본다.
  넘었으면 새 unit 을 시작할 때 세션을 교체하는데, 이관 기준 tree 가 마지막 unit 의 완료 시점이라 지금 작업 트리와 달라 `WORKER_SESSION_MISMATCH` 로 멈춘다. `--new` 로 처음부터 하지 않는다. detail 이 보여 주는 바뀐 경로를 사용자가 승인하면 승인 값으로 완료 unit 을 유지한 채 이어 간다(`exit-states-resume.md` 의 그 절).
- 워커 요청이 dispatch 된 뒤 결과가 수용되기 전(`DISPATCHED`·`RESULT_READY`)에는 원장에 결정을 붙이거나 초안을 두지 않는다. 계약 변경 계획(`CONTRACT_CHANGE_APPROVAL_REQUIRED`)으로 멈출 것 같지만, 실제로는 impl 합의가 무효가 되어 `NATIVE_PENDING_CONTRACT_STALE` 로 그 워커 결과를 버려야 했다(feature_002 unit 01 — 결과 폐기, 작업 트리 원복, `discard`, 재합의). 새 결정은 러너가 `NEED_USER` 등으로 멈춰 처리 중인 native 요청이 없을 때 붙인다.
- 한 unit 의 DOC_GAP 여러 개가 그 unit IMP 의 changes 밖 경로를 각각 걸면 `--apply-decision` 은 `DECISION_INPUT_INVALID`(`cannot identify one contract record. record_ref candidates: .`)로 거부된다. `scope_extension` 은 답 하나에만 둘 수 있는데(`decision/scope.sh`), 대상 IMP 판정은 답마다 자기 답의 확장만 뺀 경로로 한다(`decision/targets.jq` `gap_target`). 후보가 비어 `record_ref` 로도 못 고른다. 이때는 답을 고쳐 다시 내지 않고 수동 경로로 간다(feature_002 unit 09, 10). 순서는 다음과 같다.
  1. `.agent-work/doc-gap-scope-extension.json` 에 모든 확장 경로를 한 gap key 로 쓴다.
  2. 같은 목록을 그 key 의 답에만 넣어 `--record-decision` 으로 기록한다.
  3. `--contract-draft` 초안에 gap key 마다 REQUIRED DEC 를 하나씩 더한다. 형식은 러너가 만드는 것(`decision/render.jq` `gap`)과 같다.
  4. 확장 경로의 `change_refs` 는 확장 key 의 DEC 에만 둔다. 다른 DEC 에 두면 `DECISION_CHANGE_REF_OUT_OF_SCOPE` 다. `--contract-impact` 의 '미수용 초안 기준' 절로 확인한 뒤 일반 실행한다.

## 5. 러너 사본과 셀프 호스팅

- 이 저장소의 unit `targeted_test` 는 `["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-….sh:<사례>"]` 로 적는다. 부분 이름은 다른 스모크를 함께 고르고, 워커가 끝난 뒤에야 `사례 선택 실패` 로 드러난다. 그 실패를 코드 실패로 보고 수정 턴과 계약 변경을 거치느라 24분 30초를 쓴 적이 있다.
- 스킬 저장소 자신을 /feature 로 고칠 때는 이 기기의 공용 런타임을 바꾸지 않고 러너 사본(`../feature-skill-runner-<sha>`)으로 돌린다. 이 저장소의 `.claude/` 는 설치본이 아니라 소스라서 `feature-skill init` 이 거부한다.
- 이 저장소의 `TEST_CMD`·`LINT_CMD`·`CONTRACT_PREFLIGHT_CMD` 는 `.claude/feature/config.sh` 에 있다(스킬이 이 저장소 안에서 돌 때만 로더가 읽는다). 배포 템플릿인 `.claude/skills/feature/config.sh` 를 임시로 채우지 않는다. 그 값이 피처 worktree 스냅숏(B)에 들어가고, 작업 트리의 config.sh 를 복사해 쓰는 스모크가 그 값으로 돌아 피처와 무관하게 실패했다(feature_008 unit 02, 뒤 두 피처에서도 반복). 원본에서 도는 러너는 실행 중에 고친 스크립트·프롬프트를 바로 읽는다는 점도 같다.
- 관리 명령(`install.sh`·`update`·`init`·`rollback`)을 시험할 때는 `HOME`·`FEATURE_SKILL_HOME`·`CLAUDE_CONFIG_DIR` 을 모두 임시 디렉터리로 돌린다(`tests/shared-layout-fixture.sh` 의 `shared_layout_home`). `tests/run-smokes.sh` 는 임시 HOME 을 따로 만들고 그 안의 보호 위치에 쓰면 실패한다. 관리 명령 테스트는 그와 별도로 전용 임시 경로를 쓴다.
- 러너 사본(git archive)에는 Rust 런타임(`.claude/skills/feature/bin/`, git 무시)이 없어 러너가 G0 에서 `RUNTIME_ARTIFACT_INVALID` 로 멈춘다. 사본을 만든 뒤 사본의 `rust/` 에서 `cargo build --locked --release` 를 하고(cargo·rustc 가 PATH 에 있어야 한다) `bash -c 'source "$1/.claude/skills/feature/scripts/lib/runtime-artifact.sh" && runtime_artifact_stage_build "$1/rust" "$1/.claude/skills/feature/bin"' _ <사본>` 으로 스테이징한다. 이미 검증된 런타임(`tests/run-smokes.sh` 가 스테이징한 bin/)이 같은 소스에서 나왔으면 같은 방식으로 `runtime_artifact_copy <그 bin> <사본>/.claude/skills/feature/bin` 을 불러 복사해도 된다. 이 모듈은 bash 전용이다 — zsh 에서 직접 source 하면 실행 파일 목록이 나뉘지 않아 실패한다.
- 러너 사본의 TEST 래퍼는 러너가 부르는 환경 그대로 시험하고, 중첩 테스트에 `FEATURE_PROJECT_ROOT` 와 `CLAUDE_PID` 를 물려주지 않는다.
- 기준선 점검 때 `FEATURE_PROJECT_ROOT` 를 미끼 git 저장소로 export 해 미끼가 비어 있는지 본다.
- 러너 사본이나 worktree 의 `UNIT_CHECK_CMD` 등 이 세션이 만든 검사 설정은 실행 전에 실제 변경 유형과 대조해 미리 맞춘다.
- 러너 사본은 git 저장소가 아니라서 사본의 `native-agent-bridge.sh discard`·`redispatch` 가 worktree 를 찾지 못한다. 피처 worktree 루트에서 `FEATURE_PROJECT_ROOT=<피처 worktree>` 를 붙여 실행한다.

## 6. 스모크와 회귀 테스트

- 가짜 CLI 스모크는 임시 config 에서 `REVIEWER_CLI`·`FIXER_CLI`·`WORKER_CLI`·`VALIDATOR_CLI` 를 가짜 종류에 맞게 고정하고, 쓰지 않는 CLI 의 `*_BIN` 은 실패하는 스텁으로 막는다. 모델 이름이 바뀌어도 실호출이 되지 않게 한다.
- 가짜 실행기는 `--tools`·`--sandbox` 같은 플래그가 아니라 스키마 키(`blocking_issues`·`issues`·`context_updates`·`unit_id`)로 역할을 판별한다.
- native 경로를 타는 스모크는 `CLAUDE_PID` 를 unset 한다. 안 하면 세션 안에서 돌릴 때 방금 만든 임시 정의가 등록 증거 게이트에 걸린다.
- Claude Code 전사·훅 입력을 흉내 내는 fixture 는 실제 전사에서 모양을 먼저 확인한다. 부모 전사는 같은 `message.id` 의 assistant 레코드마다 content 블록이 하나씩이고, 한 요청에 tool_use 가 여럿일 수 있다. 구현의 가정을 기대값으로 굳힌 fixture 는 결함을 정답으로 고정한다.
- 스모크는 `NTFY_*` 환경을 물려받지 않게 한다. `tests/run-smokes.sh` 가 이미 제거하므로 새 스모크를 직접 돌릴 때도 같은 방식으로 실행한다.
- 커밋하지 않은 `config.sh` 템플릿 변경(새 설정 줄)은 `config_fixture_reset` 한 스모크 사본에 없다. 그 설정을 쓰는 스모크는 `config_fixture_set` 으로 줄을 넣고, 작업 트리의 `config.sh` 를 기대값으로 읽지 않는다.
- 저장소 사본에서 회귀 스크립트를 돌리는 스모크는 `tests/regression.config.sh` 를 비워 고정한다. 회귀 설정 변경이 `CHANGE_ME` 거부나 가짜 CLI 고정을 우회하지 않는지 먼저 본다.
- 유료 실모델 회귀는 사용자 승인 뒤 `ALLOW_REAL_LLM_REGRESSION` 으로만 돌린다. 프롬프트·스키마를 고친 뒤에는 회귀가 필요하다고 보고하고 명령만 알려 준다.
- 실모델 회귀가 깨지면 이슈별로 문서 줄 근거를 들어 `tests/validator-cases.md` 의 이름대로 검증자 과잉(`VALIDATOR_OVERREACH`)이나 fixture 이관(`FIXTURE_NEEDS_CODE_SPEC_MIGRATION`)으로 분류한 뒤 고친다. fixture 이관은 원래 쟁점을 그대로 둔다.
- 픽스처·expected·프롬프트는 회귀 결과에 맞춰 느슨하게 고치지 않는다. 바꾸는 것은 계약 변경이라 사용자 결정이다.
- 회귀 하네스의 로그는 대상 저장소 밖에 쓴다. 안에 쓰면 읽기 전용 위반으로 전부 무효가 된다.
- 회귀의 `-j N` 풀은 첫 사례를 단독으로 먼저 돌린다. 병렬을 너무 올리지 않는다(상한은 `tests/regression-pool.sh`).
- 워커 회귀 사례는 unit 1개·작은 diff·문서에 기대 힌트 없음이어야 하고, 계약 DEC `evidence` 줄 범위가 base 의 실제 줄과 맞아야 한다.
- 메인 세션이 검사 명령을 직접 돌릴 때는 `set -o pipefail` 이나 `PIPESTATUS` 로 명령 자체의 종료 코드를 지킨다. `| tail`·`| head` 같은 필터로 끝나는 파이프라인의 성공을 검사 통과로 보고하지 않는다.
- 공용 저장소(`<home>/…`)에 새로 쓰는 런타임 동작은 bash `store_home` 과 같은 위치를 쓰는지 계약 전에 확인한다. `FEATURE_SKILL_HOME` 이 없을 때 `store_home` 은 실행 중인 버전이 든 저장소이고 `release_home` 은 XDG 기본값이다. 후자만 따르면 `FEATURE_SKILL_HOME` 을 비우고 임시 저장소로 도는 스모크(`smoke-shared-layout.sh`)가 실제 홈에 쓴다.
- 피처가 새로 만든 스모크는 리뷰 전에 파일마다 묶음 시간의 합을 잰다. 최종 검사에서 한 파일이라도 파일 한도를 넘으면 러너는 `VERIFY_TIMEOUT` 으로 멈추고, 같은 실행에서 난 일반 실패도 verify-fix 로 가지 않는다. 일반 실패가 함께 있었는지는 detail 에 실리는 로그 끝의 `실패 종류:` 줄로 본다.
  묶음이 하나씩 이어 돌아도 한도 안에 들도록 파일을 나누고, 나눈 뒤에는 사례 ID 와 본문을 나누기 전 파일과 대조한다.
- trap 을 건 감시자 서브셸(`trap '…' TERM` 다음 `sleep N & wait "$!"`)이 sleep 을 띄운 직후·`wait` 에 들기 전에 TERM 을 받으면 macOS `/bin/bash` 3.2 는 trap 을 `wait` 가 끝날 때, 곧 마감까지 미룬다. 감시자를 멈출 때는 `kill -TERM` 을 한 번만 보내지 않고 `kill` 이 실패할 때까지 다시 보낸 뒤 `wait` 한다(`fast-check.sh` 의 `_bounded_dog_stop`, `tests/run-smokes.sh` 의 `run_one`). 한 번만 보내면 바로 끝난 스모크가 마감까지 묶여 TIMEOUT 으로 적힌다. usage-undercount 의 finalize 병합 검사는 `smoke-run-smokes.sh` 사례 16 하나가 이렇게 1200초를 기다려 `FINALIZE_MERGE_FAILED` 로 멈췄다.

## 7. 백그라운드 작업과 알림

- 백그라운드 작업 완료 알림을 답변에 직접 만들어 쓰지 않는다. native 결과·재개 판정은 `references/native-agent.md` 의 절차를 따른다.
- 러너는 Bash 도구 타임아웃을 넘기므로 `nohup` 으로 띄우고 Monitor 로 `run-state.json` 을 본다. macOS 에는 `setsid`·`timeout` 이 없다(러너를 `timeout` 으로 감싸면 exit 127 로 실행조차 안 된다).
- 결과는 `summary.txt`·`*.status`·프로세스 목록 같은 1차 자료로만 판정한다.
- 종료 대기는 scratchpad 의 스크립트 파일로 돌린다. 인라인 `pgrep -f`·`pkill -f` 는 자기 셸 래퍼의 명령줄과 겹친다. 그래서 대기는 끝나지 않고 pkill 은 자기 셸을 죽인다. `pre_bash_guard.sh` 가 Claude 세션(오케스트레이터·native·claude 워커)의 Bash 명령 안의 `-f`·`--full` 형태를 막는다. codex 워커의 `worker_guard.sh` 에는 이 규칙이 없다.
- native 워커가 끝나지 않는 백그라운드 명령을 남기면 Claude Code 는 그 Agent 의 다음 `SubagentHandback` 을 거부한다. 그러면 다음 요청에서 워커가 평문으로만 답하고 러너는 `NATIVE_REPORT_UNUSABLE`(ENV_ERROR)로 멈춘다. 워커 전사에서 종결 알림이 없는 백그라운드 task 를 찾아 요청 state·task id 와 함께 사용자에게 보고한다. 끊을지는 사용자가 정한다(`native-agent.md` 의 "그 밖의 중단"). 끊기로 하면 TERM 으로 끊고, 그 Agent 의 finished 알림을 받은 뒤 같은 명령으로 재실행한다.
- 러너 무진행 감시와 STALL 처리는 `pipeline-contracts.md`, Agent 완료 뒤 재개는 `native-agent.md` 를 본다.

## 8. 산출물 전달

- 외부 리뷰용 `*.patch` 는 수정할 때마다 같은 턴에 다시 만든다. 실제 index 를 건드리지 않게 임시 index 로 만든다.
- 절차: `git rev-parse --git-path index` 가 준 파일을 scratchpad 로 복사(linked worktree 에는 `.git/index` 경로가 없다) → `GIT_INDEX_FILE=<사본> git add -A -- . ':!*.patch' ':!*.DS_Store'` → `GIT_INDEX_FILE=<사본> git diff --cached HEAD > <patch>` → `git apply --check -R` 로 확인.
- 어느 patch 가 현재 작업 것인지는 추정이므로 새 작업이면 파일명을 사용자에게 확인한다.
- `/feature-patch` 출력이 이 세션이 읽을 수 없는 폴더(다른 원본의 `.agent-work/`)에 있으면 읽을 수 있는 폴더로 복사해 게시한다.

## 9. 구현 문서와 worker 환경

- 계약 작성 계획은 활성 검사와 선언된 정책 경로만 보여 준다. 구현 계약 확정 전에 변경 범위 기존 파일의 기준선 위반을 직접 확인한다. 이번 수정 경로와 필요한 검사 정책 변경은 사용자와 확인해 해당 IMP 의 changes·적용 순서에 포함하고, 범위 밖 포맷 변경은 워커에게 맡기지 않는다.
- 공용 타입에 필수 필드를 더하면 worktree 에서 임시로 넣고 컴파일러(`tsc --noEmit` 등)로 깨지는 파일을 모두 모아 범위에 넣는다. grep 은 보조다.
- 메서드 설명·삭제 예정 표시 등 불필요한 주석을 구현 계약에 요구하지 않는다. 필요한 주석은 프로젝트 conventions 와 실제 주석 검사 규칙을 따른다.
- 셸이 필요한 `targeted_test` 는 argv 계약에 맞춰 unit 진입 전에 실행 가능한 스크립트를 호출한다. `pipefail` 아래에서는 `head` 로 출력을 끊지 말고 명령 종료 코드와 출력 검사를 분리한다(EPIPE). 선택적으로 생성되는 파일은 존재하는 경로만 도구에 넘긴다.
- 새 검사 스크립트는 실행 전에 문법과 진입 가능 여부를 확인하고, 기존 코드가 새 요구를 위반하는 경우 해당 검사에서 의도한 이유로 실패하는지 확인한다.
- 새 worktree 에 없는 ignored 의존성·테스트 입력·로컬 설정은 필요한 것만 워커 진입 전에 설치하거나 준비한다. 복사 전 필요한 경로와 민감 정보 여부를 확인한다. `UNIT_CHECK_ERROR` 등 환경 오류는 환경을 복구한 뒤 기존 재개 절차를 따르고, ignored 입력은 트리 지문에 포함되지 않음을 유의한다.
- 러너는 원본의 미커밋 변경도 snapshot 하므로 초기 커밋 강제를 전제로 하지 않는다. 워커 진입 뒤 다른 세션이 worktree 를 편집하면 범위 밖 변경은 `FOREIGN_WORKTREE_CHANGE` 등으로 막히고 범위 안 동시 변경은 소유권을 구분할 수 없으므로 사용자에게 알린다.
- 워커의 `.claude/` 아래 쓰기는 권한 모드가 정한다(auto 모드는 분류기 판정 — orch-cost 의 native 워커·수정자가 `.claude/hooks/*`·`.claude/settings.json`·`.claude/skills/feature/**` 를 고쳤다). 거부되면 워커가 `UNDECIDED` 로 멈춘다. 그때 그 경로의 산출물은 scope 에서 빼고 오케스트레이터가 원본에 두며, worktree 에 파일을 더하면 `DOC_GAP_SOURCE_CHANGED` 가 난다.
- verify 가 대량 실패하면 먼저 테스트 결과 파일의 root cause 를 확인한다. 환경 오류는 코드 결함으로 넘기지 않고 `exit-states-resume.md` 의 해당 재개 절차에 따른다.
- 복구용 diff 는 `reviews/impl-attempt-NN/fix-diff-round-NN.patch` 이고 `git apply -R` 로 역적용한다. 워커가 남긴 범위 밖 변경은 되돌리지 말고 보고한다.
- codex 검증 turn 이 공백 퇴화로 끝나면(`CODEX_APP_SERVER_OUTPUT_DEGENERATE`, 감시가 못 잡는 퇴화는 `max_output_tokens` 의 `TURN_FAILED`) 재실행 전에 jsonl 앞부분에서 깨지기 전에 쓴 이슈를 읽는다. 실제 문서 실수면 직접 확인해 고치고, 재실행은 AskUserQuestion 허락 뒤 한 번만 한다.
- 테스트가 프레임워크의 자동 파일 생성(예: 스키마 변경을 마이그레이션 파일로 저장하는 기능)을 일으키는지 구현 문서 단계에서 확인해 테스트 하네스 인자로 끈다. 늦게 발견하면 워커가 못 지우는 부산물이 범위 안에 남아 gap 과 `DOC_GAP_SOURCE_CHANGED` 로 번진다.
- 승인 시안이 있는 UI 는 상태에 따라 나타나는 요소(실패 문구 등)가 주변 배치에 미치는 영향을 설계·검수에 남긴다. 리뷰어가 실제 화면 없이 "겹침"으로 판단해 수정자가 승인 시안 배치를 바꾼 사례가 있다. 실제 대상 화면을 시안과 비교하고, MANUAL AC 는 `product-acceptance.md` 에 따라 정확한 후보의 관측 증거와 필요한 사용자 판단을 남긴다.
- 결과 파일을 만드는 스크립트 unit 의 `targeted_test` 는 파일이 비어 있지 않은지만 보지 말고 알려진 값 하나 이상(예: 시나리오별 호출 수가 0 이 아님)을 단언한다. 존재만 보면 수정자가 실행하지 않고 고친 집계 결함이 최종 검증까지 통과한다.
- 기준 구현과의 parity 를 요구하는 계약은 그 구현의 실제 동작을 실행해 확인한 뒤 쓴다. 확인 안 한 서술(예: "JS 는 이 입력을 U+FFFD 로 쓴다")이 REQUIRED 결정에 들어가면 리뷰가 attempt 마다 같은 이슈를 다시 낸다.
- REQUIRED 결정에 "모두 예산 안에 끝내고 join 한다" 같은 절대 문구를 쓸 때는 사용자 공간에서 보장할 수 없는 경우(커널 안에서 막힌 write 등)를 예외로 함께 적는다. 빠지면 FIX 로 닫을 수 없는 리뷰 이슈가 교착까지 간다.
- 두 런타임 출력을 비교하는 스모크에 사례를 더할 때는 응답과 이벤트의 읽기 경계를 고정하는 스위치(`FAKE_PARITY_SYNC_MS`)를 함께 쓴다. 실패나 `INCONCLUSIVE` 를 단독 재실행 통과로 덮지 않는다(판정 불가의 뜻은 저장소의 `docs/testing.md`).
- 검사 대상 제외와 `targeted_test` 작성은 `impl-docs.md` 를 본다.
- `targeted_test` argv 에 결과 폴더 경로를 넣지 않는다. 사슬 복구는 argv 에 적힌 gitignore 대상 경로를 고정 입력으로 보고 디렉터리면 계획을 `STATE_UNREADABLE` 로 막는다. 스크립트가 라벨을 받아 폴더를 정하게 한다.
- 이름 규칙처럼 모든 unit 에 걸리는 DEC 의 `implementation_refs` 에 IMP 를 전부 적으면, IMP 하나의 문구만 바뀌어도 모든 완료 unit 이 stale 이 된다. 전역 규칙은 conventions 에 두거나 unit 마다 DEC 를 나눈다.

## 10. finalize 와 동시 피처

- 설계가 DONE 뒤 finalize 전 실측을 정했으면 worktree 를 건드리지 않고 사본에서 잰다. 기준선은 `git archive <bootstrap tree>`, 수정 후는 worktree 를 `.git`·의존성 폴더·`.agent-work` 를 빼고 rsync 한다. 측정 전후 worktree 의 `git status --porcelain` 과 `git diff` 해시가 같은지 보고 결과를 `.agent-work/notes.md` 에 적되, MANUAL AC 실측은 `product-acceptance.md` 의 후보 결속 관측 증거와 receipt 로 제출한다.
- 같은 저장소에 다른 피처 worktree 가 진행 중이면 finalize 질문에 반영 순서와 feature-scope.json 범위 겹침을 함께 묻는다.
- 원본 스킬(embedded)로 도는 피처가 둘 이상이면 하나를 finalize 하는 순간 다른 피처의 러너 스크립트·프롬프트·`config.sh` 가 바뀐다. 워커 프롬프트 변경은 `WORKER_SESSION_MISMATCH`, config 덮어쓰기는 `CHANGE_ME` 거부로 나타났다(feature_008 finalize → feature_009). 진행 중인 피처가 끝난 뒤 finalize 하거나 피처마다 러너 사본을 쓴다. 이미 겹쳤으면 지문 입력 파일만 피처 시작 시점으로 잠시 되돌리고(백업 보관) 그 피처의 finalize 전에 복원한다 — 복원하지 않으면 병합 검사가 그 임시 값 때문에 실패한다.
- DONE 이후 변경의 재승인은 `done-finalize.md`, Advisor 가 섞인 요청의 사용량은 저장소의 `docs/telemetry.md` 를 본다.
- `NEED_USER` 등으로 멈춘 피처를 파이프라인 밖에서 끝냈으면 worktree 를 지우지 않고도 Feature Watch 목록에서 닫을 수 있다. 사용자가 종료를 확인한 뒤 worktree 의 `.agent-work/watch-superseded.json` 에 `{"version":2,"user_confirmed":true,"closed_at":"<RFC 3339>","run_state_sha256":"<run-state.json 의 sha256>"}` 를 쓰면 `최근 종료` 에 "사용자 확인으로 종료"로 나온다. worktree 를 먼저 지우면 이 기록을 남길 곳이 없어 목록에서 사라지기만 한다.
