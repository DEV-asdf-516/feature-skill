---
name: feature-patch
description: feature 파이프라인이 만든 피처 하나의 변경분(B→F patch)을 파일 목록·증감 막대·파일별 diff·복사·다운로드 버튼이 있는 비공개 claude.ai 페이지(Artifact)로 올린다. finalize 뒤에는 archive 의 feature.patch, finalize 전에는 피처 worktree 의 지금 상태를 쓴다. 사용자가 /feature-patch 를 부르거나 "피처 patch 페이지", "patch 아티팩트" 를 요청할 때만 쓴다. feature 러너·finalize 가 자동으로 부르지 않는다.
argument-hint: "[feature-id] [--summary <한 줄>]"
---

# feature-patch

피처 하나의 patch 를 페이지로 만든다. 페이지는 `index.html` 과 `patch.txt` 두 파일이고, 페이지가 `patch.txt` 를 읽어 파일 목록·증감·diff 를 그린다. 빌드는 `<skill_dir>/scripts/feature-patch.sh` 가 하고, 이 스킬은 실행·확인·게시만 한다.
`<skill_dir>` = 공용 진입 문서가 준 `skill_dir=` 디렉터리. 그 문서를 거치지 않았으면(프로젝트 사본) 이 저장소의 `.claude/skills/feature` 다.
커밋·finalize·worktree 정리는 하지 않는다. 원본·worktree·index·브랜치는 읽기만 한다.

## 절차

1. **피처를 시작한 원본 working tree 에서** 실행한다(원본은 main 체크아웃이거나 연결된 worktree 다). 다른 working tree 에서 실행하면 finalize 기록을 가진 원본이 하나일 때만 그것을 쓴다.
   - 인자에 id 가 없으면 `bash <skill_dir>/scripts/feature-patch.sh --list` 로 후보(finalize 전 worktree·모든 원본의 archive 기록)를 보고, 이번 대화에서 다룬 피처가 하나로 정해지면 그것을 쓰고 아니면 AskUserQuestion 으로 묻는다.
2. 빌드: `bash <skill_dir>/scripts/feature-patch.sh --feature <id>` (사용자가 준 `--summary` 는 그대로 넘긴다)
   - 출처: 피처 worktree 가 있으면 그 지금 상태(B→지금 F), 없으면 원본의 최신 유효 finalize archive 의 `feature.patch`. 출력 JSON 의 `origin` 이 어느 쪽인지, `origin_root` 가 어느 원본인지 말한다.
   - 여러 원본에 같은 id 의 기록이 있거나 그 원본에 유효한 기록이 없으면 원인을 내고 멈춘다. 여러 원본이면 어느 원본인지 사용자에게 묻고 그 working tree 에서 다시 실행한다. 유효한 기록이 없으면 원인을 사용자에게 알리고, 기록을 고치거나 다른 원본의 것으로 대신하지 않는다.
   - 결과 폴더 `out_dir` = `<원본>/.agent-work/feature-patch/<id>/` (`index.html`, `patch.txt`, `meta.json`).
   - 부제는 `--summary` 가 없으면 `feature <id> 변경분` 이다. 출력의 `agent_work` 폴더에서 `feature-contract.json` 의 `request.requirements`(없는 옛 피처는 그 폴더의 옛 설계 문서)를 읽고 피처가 무엇을 바꿨는지 한 문장으로 요약해 `--summary "<문장>"` 으로 한 번 더 실행한다. 사용자가 `--summary` 를 줬으면 이 단계는 건너뛴다.
3. 게시 전 확인: `patch.txt` 를 끝까지 읽는다(게시 도구가 요구한다). 출력의 `[secret candidates]` 줄과 `.env*`·설정 파일 hunk 를 확인하고, 실제 키·토큰·비밀번호 값이 보이면 게시하지 않고 사용자에게 알린다.
4. 게시(이번 세션에서 아직 안 읽었으면 Artifact `guide` 의 pages 주제를 먼저 읽는다):
   - `out_dir/artifact.json` 이 없으면 새로 만든다: `publish_files`, `title` = 출력의 `title`, `icon: "code"`, files = `index.html`(as `index.html`), `patch.txt`(as `patch.txt`). 받은 slug·URL 을 `out_dir/artifact.json` 에 `{"slug": "...", "url": "..."}` 로 쓴다. 이어서 `declare_capabilities` 에 `slug`, `base_version`(방금 게시한 version), `capabilities: {"downloads": true}` 를 준다.
   - 있으면 같은 URL 로 다시 올린다: `read_declaration` 에 `downloads` 가 없으면 먼저 `declare_capabilities` 로 기존 선언에 `"downloads": true` 를 더한다(새 version 이 생긴다). 그다음 `get_artifact` 로 live version·read 값을 받고 `list_files` 를 한 번 부른 뒤 `publish_files` 에 `slug`, `base_version`(read 가 owner 가 아니면 `shared_live` 도)과 같은 두 파일을 준다. slug 가 없어졌거나 거부되면 새로 만들고 `artifact.json` 을 바꾼다.
   - 다운로드 버튼은 `downloads` 선언이 있어야 보인다. 선언이 거부되면 페이지는 그대로 두고 버튼이 안 보인다고 보고한다.
5. 보고: URL, 출처(`origin`), 파일 수·추가·삭제 줄, 기준 tree. 페이지에는 적용 명령을 싣지 않는다.

## 참고

- patch 는 finalize 와 같은 명령(`git diff-tree -r -p --binary --no-renames B F`)으로 만든다. B 는 `feature.json.bootstrap_tree`(원본 dirty 상태까지 포함한 worktree 생성 시점 tree)라 원본의 기존 미커밋 변경은 patch 에 없다.
- finalize 전 worktree 를 쓰면 승인 이후 바뀐 내용도 그대로 들어간다(지금 상태). finalize 뒤 archive 를 쓰면 finalize 시점 그대로다.
- 같은 원본에 finalize 기록이 여럿이면 유효한 것 가운데 가장 최근 timestamp 를 쓴다. 유효한 기록은 읽을 수 있고, 피처·원본이 맞고, `feature.patch` 가 있고, 런타임 결속 사본이 서로 같다. 건너뛴 더 최근 기록은 `[WARN]` 으로 알린다.
- `--list` 의 archive 줄은 피처·timestamp·상태이고, main 체크아웃 밖의 기록에는 네 번째 열로 원본 경로가 붙는다. 쓸 수 없는 기록의 상태는 `INVALID` 다.
- 페이지 모양을 바꿀 때는 스킬 소스 저장소의 `.claude/skills/feature/templates/feature-patch.html` 을 고친다(설치된 공용 버전은 고치지 않는다). 자리 표시자 `__TITLE__ __SUB__ __FILES__ __ADD__ __DEL__ __BASE__ __ORIGIN__ __SHA__ __BYTES__ __DOWNLOAD__` 는 스크립트가 채운다(TITLE·SUB·BASE·ORIGIN·DOWNLOAD 는 HTML escape).
- 다운로드 파일명은 `feature-<id>.patch.txt` 다. `downloads` 가 `.patch` 확장자를 거부한다. 내용은 `patch.txt` 와 바이트까지 같아 `git apply` 에 그대로 쓴다.
