#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/contract/consensus.sh
# 문서 합의 체크포인트 공용 정의(합의 문서·사용자 결정·conventions·PASS/upstream 지문·PASS 판정).
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# (분리 전 config.sh 기준 1625–1768)
# =============================================================

# ---------- 문서 합의 체크포인트 공용 정의 (consensus-loop.sh 와 feature-run.sh 가 같은 것을 써야 한다) ----------
# 지문 세 종류 — 재개 지점은 "누가 무엇을 바꿨는가"에 따라 달라지므로 하나로 합치지 않는다(입력은 계약 정본·원장 — design 4.10).
#   editable : 디자이너가 고치는 절 + 원장. DESIGNER_PENDING 에서 달라졌으면 디자이너 부분 실행.
#   upstream : 디자이너 입력이지만 이 루프가 고치지 않는 것(+ target 범위의 USER_DECISION + conventions). 달라졌으면 저장된 리뷰 자체가 무효 → Round 1 부터.
#   pass     : 합의된 입력 전체. PASS 가 현재 입력에 대한 것인지.
# conventions 는 검증자 프롬프트에 본문이 그대로 들어가는 판정 입력이다 — 내용이 바뀌면 옛 규칙으로 받은 design·impl PASS 는 현재 입력에 대한 PASS 가 아니다.
# 파일 내용 스트림(경로 + 내용, NUL 구분) — 계약과 무관한 기존 지문(구현 단위 lock·완료 기록·native 입력 등)이 쓴다.
_fingerprint_files() { # file... → NUL 구분 내용 스트림
  for file in "$@"; do
    [ -f "$file" ] || continue
    printf '%s\0' "$file"; cat "$file"; printf '\0'
  done
}
# 지문(합의 PASS·unit 전역 계약·승인 계약 문서·워커 세션 계약)에 넣는 conventions 내용 → stdout. 반환 1 = 없음.
# 자기 무효화 예외: conventions.md 가 이 피처의 범위(feature-scope 의 files — lock 이 있으면 lock)에 **정확히** 들어 있으면 이 피처의 산출물이다.
#   워커가 고친 규칙으로 합의·unit 계약·승인·세션 지문이 바뀌면 피처가 자기 입력을 무효로 만들어 끝까지 갈 수 없다(feature 061).
#   그래서 워커 기준선(worker-baseline.tree — 처음 워커 진입 때 한 번 기록)이 있으면 작업 트리 파일 대신 기준선 tree 의 내용을 쓴다.
#   기준선 기록 직전까지는 작업 트리 파일로 판정하므로(합의 PASS 가 현재 파일에 유효해야 워커에 진입한다) 고정되는 내용은 합의가 본 내용과 같다.
# 예외는 범위 안일 때만이다 — 범위 밖이면(new_file_roots 아래도 해당 없음: 기존 파일 수정은 위반) 기준선이 있어도 작업 트리 파일 그대로라
#   conventions 변경은 종전처럼 합의·unit 계약·승인·세션을 무효로 만든다. 기준선이 유효한 tree 가 아니면 '없음'으로 떨어져 지문이 달라진다(fail closed).
# 역할 프롬프트에 싣는 본문은 이 함수가 아니라 작업 트리 파일이다(load_project_conventions / load_worker_rules) — 뒤 unit 워커·리뷰어·수정자는 바뀐 규칙을 본다.
conventions_contract_content() {
  local rel="${CONVENTIONS_FILE#"$PROJECT_ROOT"/}" tree
  if [ -n "${CONVENTIONS_FILE:-}" ] && [ "$rel" != "$CONVENTIONS_FILE" ] && [ -f "$WORK_DIR/worker-baseline.tree" ] \
     && SCOPE_MANIFEST_OVERRIDE="" path_in_exact_feature_files "$rel" \
     && ! git -C "$PROJECT_ROOT" check-ignore -q -- "$rel" 2>/dev/null; then   # gitignore 된 파일은 기준선 tree 에 담기지 않는다 — '기준선에 없음'과 구별할 수 없으므로 예외를 적용하지 않는다
    tree="$(cat "$WORK_DIR/worker-baseline.tree")"
    git -C "$PROJECT_ROOT" cat-file -e "$tree:$rel" 2>/dev/null || return 1
    git -C "$PROJECT_ROOT" cat-file blob "$tree:$rel"
    return
  fi
  [ -f "${CONVENTIONS_FILE:-}" ] || return 1
  cat "$CONVENTIONS_FILE"
}
# 작업 트리의 conventions.md 가 계약 지문에 고정된 내용과 다른가 — 범위 안 conventions 를 이 피처가 바꾼 경우에만 참이다(범위 밖이면 두 내용이 같은 파일이다).
# 같은 세션을 잇는 워커 재개 턴이 최초 턴의 옛 [PROJECT CONVENTIONS] 블록 대신 현재 파일을 받게 하는 데 쓴다.
conventions_drifted_from_contract() {
  local a=ABSENT b=ABSENT
  if conventions_contract_content >/dev/null; then a="$(conventions_contract_content | sha256_stdin)" || return 1; fi
  if [ -f "${CONVENTIONS_FILE:-}" ]; then b="$(sha256_stdin < "$CONVENTIONS_FILE")" || return 1; fi
  [ "$a" != "$b" ]
}
# 프로젝트 conventions → NUL 구분 스트림 (지문 입력). 경로가 아니라 고정 라벨을 쓴다(내용만 지문에 들어간다).
# 없으면 고정 부재 표지만 낸다 — conventions 없는 프로젝트의 지문은 실행마다 같고, 파일이 생기거나(빈 파일 포함) 사라지면 달라진다.
consensus_conventions_stream() {
  if conventions_contract_content >/dev/null; then
    printf 'conventions:present\0'; conventions_contract_content; printf '\0'
  else printf 'conventions:absent\0'; fi
}
# 합의 지문 세 종류(design 4.10): 계약 정본·원장에서 feature-contract fingerprint-input 이 라벨 붙인 canonical 입력을 내고,
# upstream·pass 에는 conventions 스트림(기준선 tree 예외 그대로)을 덧붙인다. stage·TOON 표현·projection·DISPOSITION 은 upstream·pass 에 들어가지 않는다.
#   editable : 디자이너가 바꾸는 것(design: design 절 / impl: implementation·approach·units 절) + 원장 전체(disposition append 포함)
#   upstream : 이 루프가 바꾸지 않는 입력(design: request 절·request.txt·SRC 파일·scope=design 결정 / impl: + design 절·scope=impl 결정)
#   pass     : 합의된 입력 전체(upstream + 대상 절, request.txt sha 제외 — G0 가 따로 막는다)
# 입력 스트림 생성이 실패하면 해시를 내지 않는다: 잘린 스트림의 해시가 기록·비교되면 다른 런타임에서 같은 입력의 지문이 어긋난다.
contract_fingerprint_hash() { # kind with-conventions(0|1) → stdout sha256 / 실패면 stdout 비움 + stderr + 1
  local h
  h="$(set -o pipefail; { contract_fingerprint_stream "$1" && { [ "$2" = 0 ] || consensus_conventions_stream; }; } | sha256_stdin)" \
    || { echo "[FAIL] FINGERPRINT_INPUT_FAILED: 계약 지문 입력($1)을 만들지 못했다" >&2; return 1; }
  printf '%s\n' "$h"
}
consensus_editable_fingerprint() { contract_fingerprint_hash "$1-editable" 0; } # design | impl
consensus_upstream_fingerprint() { contract_fingerprint_hash "$1-upstream" 1; } # design | impl
consensus_pass_fingerprint() { contract_fingerprint_hash "$1-pass" 1; } # design | impl
# 리뷰 JSON 내용 검증 — 체크포인트가 가리키는 파일이 존재한다는 것만으로 PASS/APPROVE 를 복원하지 않는다.
valid_spec_pass_review() { # review.json
  [ -f "$1" ] && jq -e --argjson v "$VALIDATOR_CONTRACT_VERSION" \
    '.schema_version==$v and .verdict=="PASS" and (.blocking_issues|length)==0' "$1" >/dev/null 2>&1
}
valid_impl_approve_review() { # review.json
  [ -f "$1" ] && jq -e --argjson v "$REVIEWER_CONTRACT_VERSION" \
    '.schema_version==$v and .verdict=="APPROVE" and (.issues|length)==0' "$1" >/dev/null 2>&1
}
# 현재 입력에 대해 유효한 합의 PASS 가 있는가: 체크포인트가 PASS 이고, 계약 버전·PASS 지문이 현재와 같고,
# 가리키는 리뷰 파일이 해당 round 의 실제 PASS 리뷰여야 한다. 러너의 stage 결정과 루프의 PASS 재사용이 함께 쓴다.
consensus_pass_current() { # design | impl
  local target="$1" checkpoint="$WORK_DIR/consensus-$1.json" fp review round
  [ -f "$checkpoint" ] || return 1
  # JSON 값이 하나가 아니면 지문이 한 줄일 수 없다 — 조건 불충족과 같이 1
  { IFS= read -r -d '' fp && IFS= read -r -d '' review && IFS= read -r -d '' round; } < <(
    jq -nj --arg t "$target" --argjson v "$VALIDATOR_CONTRACT_VERSION" --argjson cv "$CONSENSUS_CHECKPOINT_VERSION" "$JQ_SHELL_STR_DEF"'
      [inputs] | select(length == 1) | .[0]
      | select(.version==$cv and .target==$t and .contract_version==$v and .next_step=="PASS")
      | (.input_fingerprint // "" | shell_str) + "\u0000" + (.review // "" | shell_str) + "\u0000" + (.round // 0 | shell_str) + "\u0000"' \
      "$checkpoint" 2>/dev/null) || return 1
  [ "$fp" = "$(consensus_pass_fingerprint "$target")" ] || return 1
  [ "$review" = "$WORK_DIR/reviews/validator-$target-round-$(printf '%02d' "$round").json" ] || return 1
  valid_spec_pass_review "$review"
}
