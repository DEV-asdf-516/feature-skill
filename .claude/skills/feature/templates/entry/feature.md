---
name: feature
description: 복잡한 피처를 다중 에이전트 합의 파이프라인으로 처리한다. 오케스트레이터가 사용자 요구 원문(request.txt)과 구조화 피처 계약 초안(TOON — 설계 절, 이어서 구현·방식·unit 절)을 쓰고, 러너(feature-run.sh)가 초안을 정본으로 수용해 검증자 합의 → 워커 구현 → 리뷰 수렴 → 최종 테스트를 기계적으로 연결하며, 사용자 판단이 필요한 지점에서만 오케스트레이터로 돌아온다. 사용자가 "feature" 또는 "피처"를 명시하며 기능 구현을 요청할 때 사용한다. 사소한 수정·단일 파일 변경에는 사용하지 않는다.
---
<!-- managed-by: feature-skill entry — do not edit by hand (feature-skill update rewrites it) -->

# feature

이 문서는 피처가 쓸 런타임 버전을 고르기만 한다. 절차는 고른 버전의 `SKILL.md` 에 있다.

1. 피처 id 를 정한다. 새 피처면 지금부터 쓸 id, 이어서 하는 피처면 그 피처의 id 다.
2. 프로젝트 저장소(또는 그 피처의 worktree) 안에서 실행한다.

   ```bash
   "__FEATURE_SKILL_STORE__/bin/feature-skill" entry --feature <id>
   ```

   - exit 1 이면 출력된 메시지를 사용자에게 그대로 알리고 멈춘다. 다른 버전이나 다른 위치의 스킬로 대신하지 않는다.
3. 출력의 `skill_dir=` 디렉터리에 있는 `SKILL.md` 를 Read 로 끝까지 읽고, 그 문서만 따른다. 그 문서의 `<skill_dir>` 은 이 디렉터리다.
4. 컨텍스트가 압축됐거나 세션을 재개했으면 2번과 3번을 다시 한다. 기억에 남은 경로나 절차로 이어 가지 않는다.
