---
name: feature-patch
description: feature 파이프라인이 만든 피처 하나의 변경분(B→F patch)을 파일 목록·증감 막대·파일별 diff·복사·다운로드 버튼이 있는 비공개 claude.ai 페이지(Artifact)로 올린다. finalize 뒤에는 archive 의 feature.patch, finalize 전에는 피처 worktree 의 지금 상태를 쓴다. 사용자가 /feature-patch 를 부르거나 "피처 patch 페이지", "patch 아티팩트" 를 요청할 때만 쓴다. feature 러너·finalize 가 자동으로 부르지 않는다.
argument-hint: "[feature-id] [--summary <한 줄>]"
---
<!-- managed-by: feature-skill entry — do not edit by hand (feature-skill update rewrites it) -->

# feature-patch

이 문서는 피처가 쓴 런타임 버전을 고르기만 한다. 절차는 고른 버전의 feature-patch 문서에 있다.

1. 피처 id 를 정한다. 인자에 id 가 없으면 `--feature <id>` 를 빼고 2번과 3번을 한 뒤, 그 문서의 절차로 id 를 정하고 2번부터 다시 한다.
2. 프로젝트 저장소 안에서 실행한다.

   ```bash
   "__FEATURE_SKILL_STORE__/bin/feature-skill" entry --skill feature-patch --feature <id>
   ```

   - exit 1 이면 출력된 메시지를 사용자에게 그대로 알리고 멈춘다. 다른 버전이나 다른 위치의 스킬로 대신하지 않는다.
3. 출력의 `document=` 파일을 Read 로 끝까지 읽고, 그 문서만 따른다. 그 문서의 `<skill_dir>` 은 출력의 `skill_dir=` 디렉터리다.
4. 컨텍스트가 압축됐거나 세션을 재개했으면 2번과 3번을 다시 한다. 기억에 남은 경로나 절차로 이어 가지 않는다.
