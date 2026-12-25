#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/state/doc-gap/scope-extension.sh
# 구현 후 DOC_GAP 의 범위 확장 — 요청 검증·적용·승계.
# scripts/lib/state/doc-gap.sh 가 source 한다 — 직접 실행하지 않는다.
# =============================================================

# =============================================================
# 구현 후 DOC_GAP 의 범위 확장(scope extension) — unit 워커 gap 전용, 모델 호출 0회
#   unit 워커 gap 의 사용자 결정이 그 unit scope 밖 파일(설정 파일·인접 코드 등)을 요구할 때, 계약의 IMP changes·unit 분할·순서·targeted test 는 그대로 두고
#   **정확한 파일 경로의 추가만** 사용자 해결 경로 안에서 허용한다 — impl 재합의(검증자·디자이너)로 돌아가지 않는다. 그 밖의 범위 변경은 종전대로 DOC_GAP_SCOPE_EXCEEDED.
#   입력: 오케스트레이터가 사용자에게 파일 목록을 확인받은 뒤 쓰는 요청 파일 $DOC_GAP_SCOPE_EXT_FILE (러너가 검증·적용한 뒤 .used.<ts> 로 소비한다)
#     {"version":2, "gap_tag":"<이 체크포인트 gap 의 key>", "gap_impl_fingerprint":"<체크포인트의 gap_impl_fingerprint — 중단 사유에 표기>",
#      "unit_files":{"<gap unit id>":["<경로>", …], "<진행 흔적이 없는 뒤 unit id>":["<경로>", …]}}
#     feature-scope.json·implementation-units.json 과 두 lock 은 사람이 고치지 않는다 — 러너만 고친다(원본과 lock 에 같은 내용 = 정본 + 적용된 확장의 projection).
#   승인 결속(_doc_gap_ext_decision_violation): 요청의 근거는 그 gap 의 답 USER_DECISION(doc_gap_answer_line 이 고르는 마지막 레코드)이다. 그 레코드는 ① question 에 gap 의 질문 문구를
#     그대로 담고(공백 차이 무시) ② 답이 플레이스홀더가 아니며 ③ scope_extension([{unit, paths}])에 사용자가 확인한 파일 목록을 담고,
#     그 목록이 요청 unit_files 와 unit·경로 집합으로 같아야 한다. 이 엄격한 답 검사는 범위 확장에만 쓴다(종전 답 인정 규칙·이미 수리된 체크포인트는 그대로).
#     목록이 답 레코드 안에 있으므로 decision_sha256(답 레코드 canonical 해시)이 목록까지 묶는다 — 기록 뒤 다른 답을 붙이면 이어 적용하지 않는다.
#   허용: gap unit(완료되지 않음, 필수 키)과 그 뒤의 진행 흔적 없는 unit 의 scope.files 에 경로 추가 + 그 합집합을 feature-scope 의 files 에 추가(이미 있으면 그대로).
#   거부(DOC_GAP_SCOPE_EXTENSION_INVALID): 완료·진행 중인 다른 unit, 리뷰·review-gap·verify 의 gap, 디렉터리·glob·gitignore 된 경로, 하네스 게이트·VCS 영역(_doc_gap_ext_harness_path — WORK_DIR·.git·.codex·.claude 의 hooks/settings/agents/ALLOW_* 플래그·지금 실행 중인 스킬 디렉터리), conventions 파일,
#     검사 정책 입력(TEST/LINT/FAST_CHECK/UNIT_CHECK/RISK_VERIFY 명령·모든 unit 의 targeted_test argv 가 가리키는 파일·UNIT_CHECK_POLICY_PATHS — _doc_gap_ext_policy_path) — 규칙 완화 여부를 러너가 판정할 수 없다.
#     제어 문자(탭·줄바꿈 등)가 든 경로도 거부한다(tree entry 대조·승인 목록 표기를 확정할 수 없다).
#     하네스 게이트·conventions·검사 정책·디렉터리·gitignore 판정(_doc_gap_ext_protected_why)은 설정·무시 규칙에 달렸으므로 재개(APPLYING·APPLIED)마다 다시 본다.
#     git check-ignore 가 0/1 이 아닌 종료(심볼릭 링크 아래 경로 등)면 무시되지 않은 경로로 넘기지 않고 판정 실패로 멈춘다.
#     '검증을 약화하는 변경'의 의미 판정기는 없다. 추가된 파일의 실제 변경은 전체 리뷰 diff 에 그대로 들어가 리뷰어가 본다.
#   외부 변경(DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE): 이 피처가 아직 소유하지 않은 추가 경로의 tree entry(mode·type·object)가 워커 기준선(worker-baseline.tree)과
#     gap 시점 source tree 사이에서 달라졌으면 누가 바꿨는지 확인할 수 없다 — 소유권 확인 전까지 멈춘다(자동 원복 없음). 내용이 같고 실행 권한만 바뀐 것도 변경이다.
#     gap 뒤의 변경은 종전대로 DOC_GAP_SOURCE_CHANGED 가 잡는다.
#   기록(doc-gap-resume.json 의 scope_extension): APPLYING(네 manifest 의 적용 전/후 해시·요청·답 레코드 해시 + 정본 sha + 적용 뒤 예상 manifest 지문(approved_frozen_hash)을
#     먼저 기록) → 파일마다 tmp+mv → APPLIED. 승인 지문은 journal 때 한 번만 정한다 — 재개는 지금 상태를 기록과 대조만 하고 새 지문을 만들지 않는다
#     (중단 중 정본이 바뀌었거나 적용 결과가 예상 지문과 다르면 멈춘다).
#     재실행은 파일마다 '적용 전 해시면 적용 / 적용 후 해시면 건너뜀 / 그 밖이면 멈춤'으로 이어 간다 — 중복 적용·부분 적용 상태로 진행하지 않는다.
#     적용 결과는 정본 + 적용된 확장의 projection 과 바이트가 같다 — 워커 진입의 projection 이 doc_gap_scope_extensions_json 을 같이 넘겨 같은 파일을 만든다(lock 과 어긋나지 않는다).
#     요청·답·manifest 가 승인 뒤 바뀌면 멈추고, 수리 뒤의 변경은 종전대로 고정된 해결 지문(resolved_impl_fingerprint)이 막는다. 한 체크포인트의 확장은 한 번이다.
#   승계: 해결 사슬이 이어지면 다음 gap 체크포인트의 prior_scope_extensions 로 넘어간다(앞 기록의 approved == 다음 기록의 base, 마지막 approved == 그 체크포인트의 manifests_hash).
#   consensus-impl.json·완료 unit 의 done.json·계약 기준 스냅샷은 건드리지 않는다.
# =============================================================
DOC_GAP_SCOPE_EXT_FILE="$WORK_DIR/doc-gap-scope-extension.json"
DOC_GAP_SCOPE_EXT_VERSION=2
DOC_GAP_EXT_DETAIL=""
_doc_gap_ext_manifests() { printf '%s\n' "$FEATURE_SCOPE_FILE" "$FEATURE_SCOPE_LOCK" "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK"; }
_doc_gap_file_sha() { if [ -f "$1" ]; then sha256_stdin < "$1"; else printf 'MISSING'; fi; }
_doc_gap_answer_sha() { printf '%s' "$(doc_gap_answer_line "$1")" | sha256_stdin; } # gap key → 답 레코드(마지막) canonical JSON 의 해시
# 적용된 범위 확장 [{unit, paths}] — 승계된 기록(prior_scope_extensions)과 이 체크포인트의 APPLIED 확장. 워커 진입의 projection 입력(design 4.9·4.11).
doc_gap_scope_extensions_json() {
  [ -f "$DOC_GAP_RESUME" ] || { printf '[]'; return 0; }
  jq -c '[((.prior_scope_extensions // []) + (if (.scope_extension.state // "") == "APPLIED" then [.scope_extension] else [] end))[]
    | .unit_files | to_entries[] | {unit:.key, paths:.value}]' "$DOC_GAP_RESUME"
}
# 원장에 사용자가 승인한 범위 확장(USER_DECISION 의 scope_extension) 가운데 지금 체크포인트의 확장 목록에도, 주어진 projection 의 feature-scope 에도 없는 경로.
# 체크포인트를 archive 로 옮긴 명시 재시작 뒤에는 그 경로가 projection 에서 빠져 lock 과 어긋난다 — 멈춤 사유가 그 원인을 이름으로 보이게 한다(판정은 바꾸지 않는다).
doc_gap_orphaned_extensions() { # projection feature-scope.json → stdout "unit:path(UD-id), …" 또는 빈 값
  [ -f "$DECISIONS_JOURNAL" ] || return 0
  local applied; applied="$(doc_gap_scope_extensions_json 2>/dev/null)" || applied='[]'
  jq -rs --argjson a "$applied" --slurpfile scope "$1" '
    ([$a[] | .unit as $u | .paths[] | "\($u) \(.)"]) as $have
    | (($scope[0].files // []) ) as $covered
    | [.[] | select(.type == "USER_DECISION" and (.scope_extension | type) == "array") | .id as $id | .scope_extension[] | .unit as $u | .paths[] as $p
       | select((any($have[]; . == "\($u) \($p)") | not) and (any($covered[]; . == $p) | not)) | "\($u):\($p)(\($id))"]
    | unique | join(", ")' "$DECISIONS_JOURNAL" 2>/dev/null || true
}
# manifest 하나의 확장 결과(stdout): 정본 + (승계된 확장 + 이번 unit_files) 의 projection 중 그 파일. lock 은 원본과 같은 바이트다.
#   계산 디렉터리는 $WORK_DIR/.doc-gap-ext 하나를 매번 덮어쓴다(파생물).
_doc_gap_ext_transform() { # manifest-path unit_files-json
  local d="$WORK_DIR/.doc-gap-ext" f
  case "$1" in "$FEATURE_SCOPE_FILE"|"$FEATURE_SCOPE_LOCK") f=feature-scope.json;; *) f=implementation-units.json;; esac
  mkdir -p "$d" || return 1
  jq -c --argjson uf "$2" '[(.prior_scope_extensions // [])[] | .unit_files | to_entries[] | {unit:.key, paths:.value}] + [$uf | to_entries[] | {unit:.key, paths:.value}]' \
    "$DOC_GAP_RESUME" > "$d/ext.json" && contract_project "$d/out" "$d/ext.json" >/dev/null && cat "$d/out/$f"
}
# 하네스 게이트·VCS 영역인가(그 경로 자체·그 아래): WORK_DIR, .git, .codex(훅·설정), .claude/hooks, .claude/settings.json, .claude/settings.local.json, .claude/agents(native 정의),
#   .claude/ALLOW_*(일회용 승인 플래그), 그리고 **지금 실행 중인 스킬 디렉터리**(FEATURE_SKILL_DIR 를 그 원본 저장소 또는 PROJECT_ROOT 기준 상대 경로로 본 것).
#   그 밖의 .claude 경로(다른 스킬·명령 등)는 막지 않는다. 러너 사본(저장소 밖의 FEATURE_SKILL_DIR)으로 이 스킬 자체를 고치는 피처라면 worktree 안의 .claude/skills/feature 는
#   실행 중인 하네스가 아니라 이 피처의 소스다 — 막지 않는다(그때도 hooks·settings·agents 는 막는다).
#   공용 배치의 런타임은 프로젝트 밖에 있다 — 프로젝트 쪽 하네스 파일인 .claude/feature(설정)와 두 스킬의 위임 파일 디렉터리를 막는다.
_doc_gap_ext_harness_path() { # path → 0 이면 하네스 게이트·VCS 영역
  local p="$1" work_rel origin r skill_rels=""
  work_rel="${WORK_DIR#"$PROJECT_ROOT"/}"
  case "$p" in
    "$work_rel"|"$work_rel"/*|.git|.git/*|.codex|.codex/*|.claude/hooks|.claude/hooks/*|.claude/settings.json|.claude/settings.local.json|.claude/agents|.claude/agents/*|.claude/ALLOW_*) return 0;;
  esac
  if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then
    case "$p" in
      .claude/feature|.claude/feature/*|.claude/skills/feature|.claude/skills/feature/*|.claude/skills/feature-patch|.claude/skills/feature-patch/*) return 0;;
    esac
    return 1
  fi
  origin="${FEATURE_ORIGIN_ROOT:-$(cd "${FEATURE_SKILL_DIR:-/nonexistent}/../../.." 2>/dev/null && pwd)}"
  for r in "${origin:-}" "$PROJECT_ROOT"; do
    [ -n "$r" ] || continue
    case "${FEATURE_SKILL_DIR:-}" in "$r"/*) skill_rels="$skill_rels${FEATURE_SKILL_DIR#"$r"/}"$'\n';; esac
  done
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$p" in "$r"|"$r"/*) return 0;; esac
  done <<< "$skill_rels"
  return 1
}
# 검사 정책 입력인가: UNIT_CHECK_POLICY_PATHS 의 선언(그 경로 자체·그 아래), 또는 검사·테스트 명령 문자열이 그 경로를 가리킨다.
#   명령 문자열: TEST/LINT/FAST_CHECK/UNIT_CHECK/RISK_VERIFY 명령 + **모든 unit 의 targeted_test**(lock·원본 manifest — 범위 확장은 scope.files 만 바꾸므로
#   부분 적용 중에도 같다). 워커가 자기 unit 이든 다른 unit 이든 그 unit 을 검증하는 스크립트를 고칠 수 있게 되면 안 된다.
#   명령은 실행·eval 하지 않고 문자열로만 본다(정적 판정). 따옴표·역슬래시를 떼고 중복 "/"·"/./"·"<세그먼트>/../" 를 접은 뒤, 경로가 단어 경계
#   (시작·공백·= : , ; | & ( ) < > ` { }) 뒤에 — 선행 "./" 나 저장소 루트 절대경로(PROJECT_ROOT·그 물리 경로)를 붙여도 — 나오거나, 동적 루트($VAR/ ${VAR}/ $(…)/) 바로 뒤에 나오고,
#   그 뒤가 경계(끝·공백·; | & ( ) < > ` , : })이면 정책 입력이다. 넓게 잡는 쪽(확장 거부)으로 틀린다 — 접미가 같은 다른 경로(src/tools/x)·확장자만 다른 이름은 아니다.
#   명령이 정책 파일을 간접으로 읽거나(스크립트 안의 설정·패키지 스크립트) 경로를 계산하면 문자열로는 알 수 없다 — 그런 파일은 UNIT_CHECK_POLICY_PATHS 에 선언해 막는다
#   (Unit 정적 검사를 쓰지 않으면 그 선언으로 재검증·사전 검사가 늘지는 않는다 — 다만 설정값은 native 요청의 검사 입력 지문에 들어가므로 요청 대기 중에 바꾸면 그 요청이 낡는다).
#   반환: 0 정책 입력 / 1 아님 / 2 판정 실패(호출자는 진행하지 않는다).
_doc_gap_ext_policy_path() { # path → 0 이면 정책 입력
  ( set -f
    for tok in ${UNIT_CHECK_POLICY_PATHS:-}; do
      t="${tok#./}"; while [ "${t%/}" != "$t" ]; do t="${t%/}"; done
      [ -n "$t" ] || continue
      case "$1" in "$t"|"$t"/*) exit 0;; esac
    done
    exit 1 ) && return 0
  local proot out tts='[]' f a
  proot="$(cd "$PROJECT_ROOT" 2>/dev/null && pwd -P)" || proot=""
  for f in "$UNITS_MANIFEST_LOCK" "$UNITS_MANIFEST_FILE"; do
    [ -f "$f" ] || continue
    a="$(jq -c '[.units[]? | .targeted_test.argv? | select(type == "array") | join(" ")]' "$f" 2>/dev/null)" || return 2
    tts="$(jq -nc --argjson a "$tts" --argjson b "$a" '$a + $b | unique')" || return 2
  done
  out="$(jq -rn --arg p "$1" --arg r1 "${PROJECT_ROOT%/}" --arg r2 "${proot%/}" --argjson tts "$tts" \
    --arg c1 "${TEST_CMD:-}" --arg c2 "${LINT_CMD:-}" --arg c3 "${FAST_CHECK_CMD:-}" --arg c4 "${UNIT_CHECK_CMD:-}" --arg c5 "${RISK_VERIFY_CMD:-}" '
    def esc: gsub("(?<c>[.\\[\\]{}()*+?^$|\\\\/])"; "\\\(.c)");
    def seg_up: "(?<pre>^|[\\s/=:,;|&()<>`{}])(?!\\.\\.(?:/|$))[^/\\s=:,;|&()<>`{}]+/\\.\\./";
    def norm: gsub("[\"'"'"'\\\\]"; "") | gsub("/{2,}"; "/")
      | until(test("/\\./") | not; gsub("/\\./"; "/"))
      | until(test(seg_up) | not; sub(seg_up; "\(.pre)"));
    ([$r1, $r2] | map(select(. != "") | esc + "/") | unique | join("|")) as $roots
    | ($p | esc) as $pe
    | "($|[\\s;|&()<>`,:}])" as $after
    | ("(^|[\\s=:,;|&()<>`{}])((\\./)+" + (if $roots == "" then "" else "|" + $roots end) + ")?" + $pe + $after) as $plain
    | ("(\\$[A-Za-z_][A-Za-z0-9_]*|\\}|\\))/" + $pe + $after) as $dyn
    | any($c1, $c2, $c3, $c4, $c5, $tts[]; norm | (test($plain) or test($dyn)))' 2>/dev/null)" || return 2
  case "$out" in true) return 0;; false) return 1;; *) return 2;; esac
}
# 추가 경로 하나의 설정·환경 의존 판정(하네스 게이트·VCS 영역 / conventions 파일 / 요구 출처 파일 / 검사 정책 입력 / 디렉터리 / gitignore) → 사유(막을 경로가 아니면 빈 출력).
#   manifest 의 진행 상태(부분 적용)와 무관하다 — 최초 검증과 중단 복구(APPLYING)·APPLIED 재개가 같은 판정을 쓴다(그 사이 설정·.gitignore·.git/info/exclude 가 바뀔 수 있다).
#   반환 1 = 판정 실패 — 그때 stdout 은 실패 사유다(호출자가 detail 에 싣는다). git check-ignore 는 0 = 무시됨(거부), 1 = 무시 안 됨(진행), 그 밖(심볼릭 링크 아래 경로 등)은 판정 실패다.
_doc_gap_ext_protected_why() { # path
  local conv_rel prc=0 err sources
  conv_rel="${CONVENTIONS_FILE:-}"; conv_rel="${conv_rel#"$PROJECT_ROOT"/}"
  if _doc_gap_ext_harness_path "$1"; then printf '%s' "하네스 게이트·VCS 영역(WORK_DIR·.git·.codex·.claude 의 hooks/settings/agents/ALLOW_*·실행 중인 스킬)"; return 0; fi
  if [ -n "$conv_rel" ] && [ "$1" = "$conv_rel" ]; then printf '%s' "conventions 파일(합의·계약 입력)"; return 0; fi
  sources="$(jq -r --arg p "$1" '[.request.sources[] | select(.path == $p) | .id] | join(", ")' "$CONTRACT_FILE" 2>/dev/null)" || { printf '%s' "요구 출처 판정 실패($1) — $CONTRACT_FILE 을 읽을 수 없다"; return 1; }
  if [ -n "$sources" ]; then printf '%s' "이 계약의 요구 출처($sources) — 고치면 설계·구현 합의가 무효가 된다. 요구를 이 피처가 바꾸지 않는 별도 문서에 두거나 finalize 뒤에 고친다"; return 0; fi
  _doc_gap_ext_policy_path "$1" || prc=$?
  case "$prc" in
    0) printf '%s' "검사 정책 입력(검사·테스트 명령·unit targeted_test 가 가리키는 파일 — 따옴표·./·저장소 루트·\$변수/ 표기 포함 — 또는 UNIT_CHECK_POLICY_PATHS) — 규칙 완화 여부를 러너가 판정할 수 없다"; return 0;;
    1) ;;
    *) printf '%s' "검사 정책 입력 판정 실패($1)"; return 1;;
  esac
  if [ -d "$PROJECT_ROOT/$1" ]; then printf '%s' "디렉터리"; return 0; fi
  prc=0; err="$(git -C "$PROJECT_ROOT" check-ignore -q -- "$1" 2>&1 >/dev/null)" || prc=$?
  case "$prc" in
    0) printf '%s' "gitignore 된 경로(작업 트리 스냅샷·범위 검사·리뷰·finalize 에 보이지 않는다)";;
    1) ;;
    *) printf '%s' "git check-ignore 실패(exit $prc, $1): $(printf '%s' "${err:-출력 없음}" | tr '\n' ' ') — 무시 여부를 확인할 수 없다"; return 1;;
  esac
}
# unit_files 전체의 보호 판정 → "unit_files[<unit>] <경로> — <사유>" 를 ' ; ' 로 이은 한 줄(없으면 빈 출력). 반환 1 = 판정 실패.
_doc_gap_ext_protected_reasons() { # unit_files-json
  local key p why out=""
  while IFS=$'\t' read -r key p; do
    [ -n "$p" ] || continue
    why="$(_doc_gap_ext_protected_why "$p")" || { printf '%s' "$why"; return 1; }
    [ -z "$why" ] || out="$out ; unit_files[$key] $p — $why"
  done < <(jq -r 'to_entries[] | .key as $k | .value[] | "\($k)\t\(.)"' <<< "$1")
  printf '%s' "${out# ; }"
}
# tree 안의 경로 하나의 entry → "<mode> <type> <object>"(없으면 빈 출력). 경로 이름은 -z 로 받는다(core.quotePath 로 따옴표가 붙지 않게).
_doc_gap_tree_entry() { # tree path
  local out
  out="$(git -C "$PROJECT_ROOT" --literal-pathspecs ls-tree -z "$1" -- "$2" | tr '\0' '\n')" || return 1
  P="$2" awk -F'\t' '$2 == ENVIRON["P"] { print $1; exit }' <<< "$out"
}
# unit 에 진행 흔적이 있는가(워커 호출·결과·완료·계약 스냅샷 중 하나라도).
_doc_gap_ext_unit_progressed() { # unit-id
  local d="$WORK_DIR/units/$1"
  [ -f "$d/done.json" ] || [ -f "$d/worker-before.tree" ] || [ -f "$d/worker-result.json" ] || [ -f "$d/before.tree" ] || [ -d "$d/contract" ]
}
# 요청과 같은 승인 목록의 표기(안내용): 답 USER_DECISION 의 scope_extension 값 [{"unit":…,"paths":[…]}] — 요청의 순서 그대로
_doc_gap_ext_token_for() { # request-path
  jq -c '[.unit_files | to_entries[] | {unit:.key, paths:.value}]' "$1"
}
_doc_gap_question_text() { # gap-key → 체크포인트의 질문(공백 정규화)
  jq -r --arg t "$1" '[.gaps[] | select(.tag == $t) | .question][0] // ""' "$DOC_GAP_RESUME" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}
_doc_gap_question_bound() { # gap-key 답-레코드 → 0 이면 그 레코드의 question 이 gap 의 질문 문구를 담는다(공백 차이 무시)
  local q; q="$(_doc_gap_question_text "$1")" || return 1
  [ -n "$q" ] && jq -e --arg q "$q" '.question | gsub("\\s+"; " ") | contains($q)' <<< "$2" >/dev/null
}
# 범위 확장의 근거인 답 레코드 검사(상태 변경 없음) → 위반 사유 한 줄(없으면 빈 출력). 반환 1 = 실행 실패.
#   대상은 doc_gap_answer_line 이 고르는 그 gap 의 마지막 답 레코드 하나다(그보다 앞의 레코드가 맞아도 인정하지 않는다 — 다른 경로가 보는 답과 같은 레코드여야 한다).
#   ① question 에 gap 의 질문 문구(공백 차이 무시) ② scope_extension 이 있다 ③ 그 목록 = 요청 unit_files(unit 집합·unit 별 경로 집합이 같다 — 순서 무시, 같은 unit 이 둘 이상이면 형식 위반)
#   답의 비어 있음·플레이스홀더는 doc_gap_answer_line 이 이미 거른다. 이 검사는 종전 답 인정 규칙을 바꾸지 않는다 — 범위 확장(파일 쓰기 범위가 넓어지는 결정)에만 더 엄격하다.
_doc_gap_ext_decision_violation() { # request-path
  local tag line cmp want
  tag="$(jq -r '.gap_tag' "$1")" || return 1
  want="$(_doc_gap_ext_token_for "$1")" || return 1
  line="$(doc_gap_answer_line "$tag")"
  [ -n "$line" ] || { printf '%s' "gap $tag 의 사용자 답(원장 USER_DECISION, link.key $tag)이 없다 — 범위 확장은 사용자 결정에 묶인다(답 레코드의 scope_extension 에 사용자가 확인한 목록 $want)"; return 0; }
  _doc_gap_question_bound "$tag" "$line" \
    || { printf '%s' "gap $tag 의 마지막 답 레코드($(jq -r '.id' <<< "$line"))의 question 이 gap 의 질문('$(_doc_gap_question_text "$tag")')을 담지 않는다 — 그 질문으로 사용자에게 확인받은 답이 아니다. 같은 답을 --record-decision 으로 다시 기록한다(replaces 에 그 id — 질문은 러너가 채운다)"; return 0; }
  cmp="$(jq -r --slurpfile r "$1" '
    if (.scope_extension | type) != "array" then "답 레코드에 scope_extension 이 없음"
    elif (.scope_extension | map(.unit) | (unique | length) != length) then "같은 unit 이 둘 이상"
    elif (.scope_extension | map({key:.unit, value:(.paths | unique)}) | from_entries) == ($r[0].unit_files | map_values(unique)) then ""
    else "다름" end' <<< "$line")" || return 1
  [ -z "$cmp" ] || printf '%s' "gap $tag 의 답 레코드의 scope_extension($(jq -c '.scope_extension // null' <<< "$line"))이 요청 unit_files 와 다르다($cmp) — 사용자에게 확인받은 목록과 요청이 같아야 한다. 요청과 같은 목록: $want"
}
# 확장 적용 뒤의 manifest 지문(_doc_gap_manifests_hash 와 같은 스트림 — 실제 경로 + 내용 — 에서 두 manifest 원본 자리만 확장 결과로 바꾼다). 파일은 쓰지 않는다.
_doc_gap_ext_expected_frozen_hash() { # unit_files-json
  local units scope
  units="$(_doc_gap_ext_transform "$UNITS_MANIFEST_FILE" "$1"; printf x)" && scope="$(_doc_gap_ext_transform "$FEATURE_SCOPE_FILE" "$1"; printf x)" || return 1
  { printf '%s\0%s\0' "$WORK_DIR/implementation-units.json" "${units%x}"; printf '%s\0%s\0' "$WORK_DIR/feature-scope.json" "${scope%x}"; } | sha256_stdin
}
# 요청 검증(상태 변경 없음). 사유는 DOC_GAP_EXT_DETAIL(' ; ' 로 연결). 반환: 0 유효 / 2 무효 / 3 외부 변경(무효 사유가 하나도 없을 때만) / 1 실행 실패.
_doc_gap_ext_validate() { # request-path
  local req="$1" gap_unit bad="" foreign="" ids id p why base_tree src_tree conv_rel after=0 key b s prc dv
  DOC_GAP_EXT_DETAIL=""
  gap_unit="$(doc_gap_field '.unit_id // ""')"
  if [ "$(doc_gap_field '.origin // ""')" != worker ] || [ -z "$gap_unit" ]; then
    DOC_GAP_EXT_DETAIL="범위 확장은 unit 워커 gap(origin worker + unit_id)에만 적용된다 — 이 체크포인트는 origin $(doc_gap_field '.origin // "?"')${gap_unit:+, unit $gap_unit}$( [ -n "$gap_unit" ] || printf ', unit 없음(리뷰·review-gap·verify 의 gap)'). 그 경로의 범위 변경은 종전대로 impl 재합의다"
    return 2
  fi
  bad="$(jq -r --argjson v "$DOC_GAP_SCOPE_EXT_VERSION" --slurpfile c "$DOC_GAP_RESUME" "$JQ_PATH_DEFS"'
    $c[0] as $c | . as $r
    | if type != "object" then "요청이 JSON 객체가 아님"
      else [ (if .version != $v then "version 은 \($v) 이어야 한다" else empty end),
             ((keys - ["version","gap_tag","gap_impl_fingerprint","unit_files"]) | select(length > 0) | "알 수 없는 필드(\(join(",")))"),
             (if (.gap_tag | type) != "string" or (([$c.gaps[].tag] | index($r.gap_tag)) == null) then "gap_tag 가 이 체크포인트의 gap tag(\([$c.gaps[].tag] | join(", "))) 중 하나가 아님" else empty end),
             (if .gap_impl_fingerprint != $c.gap_impl_fingerprint then "gap_impl_fingerprint 가 이 체크포인트의 값(\($c.gap_impl_fingerprint))과 다름 — 다른(이전) gap 을 보고 쓴 요청이다" else empty end),
             (if (.unit_files | type) != "object" or (.unit_files | length) == 0 then "unit_files 는 비어 있지 않은 {\"<unit id>\":[경로…]} 객체여야 한다"
              else (.unit_files | to_entries[]
                | if (.value | type) != "array" or (.value | length) == 0 then "unit_files[\(.key)] 는 비어 있지 않은 경로 배열이어야 한다"
                  elif any(.value[]; (type == "string" and plain_file_path) | not) then "unit_files[\(.key)] 에 저장소 상대 파일 경로가 아닌 값이 있다(절대경로·..·선행 ./·glob·빈 값 금지): \([.value[] | select((type == "string" and plain_file_path) | not) | tojson] | join(", "))"
                  elif (.value | unique | length) != (.value | length) then "unit_files[\(.key)] 에 중복 경로"
                  elif any(.value[]; explode | any(.[]; . < 32 or . == 127)) then "unit_files[\(.key)] 에 제어 문자(탭·줄바꿈 등)가 든 경로 — tree entry 대조·승인 목록 표기를 확정할 수 없다: \([.value[] | select(explode | any(.[]; . < 32 or . == 127)) | tojson] | join(", "))"
                  elif any(.value[]; test("[,;\\[\\]\\n]") or test("^\\s|\\s$")) then "unit_files[\(.key)] 에 답 줄의 승인 목록([scope-ext=…])으로 적을 수 없는 경로(, ; [ ] 줄바꿈·앞뒤 공백): \([.value[] | select(test("[,;\\[\\]\\n]") or test("^\\s|\\s$")) | tojson] | join(", "))"
                  elif (.key | test("[:;,\\[\\]\\s]")) then "unit_files 의 unit id \(.key | tojson) 에 답 줄의 승인 목록으로 적을 수 없는 문자(: ; , [ ] 공백)"
                  else empty end)
              end) ] | join(" ; ")
      end' "$req" 2>/dev/null)" || bad="요청 JSON 파싱 실패"
  [ -z "$bad" ] || { DOC_GAP_EXT_DETAIL="$bad"; return 2; }
  # 기준 상태: lock 이 있고 원본과 같으며, manifest 가 gap 기록 시점 그대로다(사람이 고친 manifest 를 확장으로 받지 않는다)
  if [ ! -f "$FEATURE_SCOPE_LOCK" ] || [ ! -f "$UNITS_MANIFEST_LOCK" ]; then DOC_GAP_EXT_DETAIL="워커 진입 lock(feature-scope.lock.json·implementation-units.lock.json)이 없다 — 확장의 기준이 없다"; return 2; fi
  if ! cmp -s "$FEATURE_SCOPE_FILE" "$FEATURE_SCOPE_LOCK" || ! cmp -s "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK"; then
    DOC_GAP_EXT_DETAIL="feature-scope.json·implementation-units.json 이 lock 과 다르다 — manifest 는 손으로 고치지 않는다(러너가 요청 파일로만 확장한다). 원본을 lock 과 같게 되돌린 뒤 재실행"; return 2
  fi
  [ "$(_doc_gap_manifests_hash)" = "$(doc_gap_field '.manifests_hash')" ] \
    || { DOC_GAP_EXT_DETAIL="implementation-units.json·feature-scope.json 이 gap 기록 시점과 다르다 — 범위 확장은 경로 추가만이고 러너가 쓴다. 그 파일을 gap 시점으로 되돌린 뒤 재실행"; return 2; }
  base_tree="$(read_worker_baseline_tree)" || return 1
  [ -n "$base_tree" ] || { DOC_GAP_EXT_DETAIL="워커 기준선(worker-baseline.tree)이 없다 — 추가 경로의 외부 변경 여부를 판정할 수 없다"; return 2; }
  src_tree="$(doc_gap_field '.source_tree // ""')"
  git cat-file -e "$src_tree^{tree}" 2>/dev/null || { DOC_GAP_EXT_DETAIL="체크포인트의 source tree($src_tree)를 읽을 수 없다"; return 2; }
  ids="$(unit_ids)" || return 1
  bad=""
  jq -e --arg u "$gap_unit" '.unit_files | has($u)' "$req" >/dev/null || bad="$bad ; unit_files 에 gap unit($gap_unit) 이 없다 — 확장은 이 gap 의 unit 에 묶인다"
  ! unit_done_valid "$gap_unit" || bad="$bad ; gap unit $gap_unit 이 이미 완료 체크포인트를 가진다"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    printf '%s\n' "$ids" | grep -qxF -- "$key" || { bad="$bad ; unit $key 는 구현 단위 manifest 에 없다"; continue; }
    if [ "$key" != "$gap_unit" ]; then
      after=0; for id in $ids; do [ "$id" != "$gap_unit" ] || after=1; [ "$id" != "$key" ] || break; done
      [ "$after" -eq 1 ] || { bad="$bad ; unit $key 는 gap unit($gap_unit) 앞의 unit 이다 — 완료된 unit 의 계약은 이 경로에서 바꾸지 않는다"; continue; }
      ! _doc_gap_ext_unit_progressed "$key" || { bad="$bad ; unit $key 는 이미 진행 흔적(units/$key/)이 있다 — gap unit 과 진행 흔적 없는 뒤 unit 만 확장할 수 있다"; continue; }
    fi
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      why=""
      if jq -e --arg id "$key" --arg p "$p" '.units[] | select(.id==$id) | .scope.files | index($p) != null' "$UNITS_MANIFEST_LOCK" >/dev/null 2>&1; then why="이미 unit $key 의 scope 에 있다"
      else
        # 하네스 게이트·conventions·검사 정책 입력·디렉터리·gitignore — 재개 경로(doc_gap_scope_extension_apply)도 같은 판정을 다시 본다
        why="$(_doc_gap_ext_protected_why "$p")" || { DOC_GAP_EXT_DETAIL="경로 판정 실패 — ${why:-$p} — 확장을 적용하지 않았다"; return 1; }
      fi
      if [ -n "$why" ]; then bad="$bad ; unit_files[$key] $p — $why"; continue; fi
      # 이 피처가 이미 소유한 경로(전체 files 에 있음 · 피처가 만든 new_file_roots 아래 파일)는 앞 unit 의 정상 변경일 수 있다 — 외부 변경 판정 대상이 아니다
      if path_in_exact_feature_files "$p" || { path_in_new_file_roots "$p" && ! path_owned_by_baseline "$base_tree" "$p"; }; then continue; fi
      # blob 해시만이 아니라 tree entry 전체(mode·type·object)를 본다 — 내용이 같고 실행 권한·심볼릭 링크 여부만 바뀐 것도 외부 변경이다
      b="$(_doc_gap_tree_entry "$base_tree" "$p")" || return 1; s="$(_doc_gap_tree_entry "$src_tree" "$p")" || return 1
      [ "$b" = "$s" ] || foreign="$foreign ; $p (워커 기준선 ${b:-없음} → gap 시점 ${s:-없음})"
    done < <(jq -r --arg k "$key" '.unit_files[$k][]' "$req")
  done < <(jq -r '.unit_files | keys_unsorted[]' "$req")
  # 승인 결속: 그 gap 의 답 줄이 실제 질문에 대한 실제 결정이고, 사용자가 확인한 파일 목록이 요청과 같다(경로 사유와 함께 모아 낸다)
  dv="$(_doc_gap_ext_decision_violation "$req")" || return 1
  [ -z "$dv" ] || bad="$bad ; $dv"
  if [ -n "$bad" ]; then DOC_GAP_EXT_DETAIL="${bad# ; }"; return 2; fi
  if [ -n "$foreign" ]; then DOC_GAP_EXT_DETAIL="${foreign# ; }"; return 3; fi
  return 0
}
# journal: 네 manifest 의 적용 전/후 해시, 요청·답 레코드 해시, 정본 sha, 적용 뒤 예상 manifest 지문(approved_frozen_hash)을 먼저 체크포인트에 쓴다(state APPLYING).
#   파일은 아직 바꾸지 않는다. 승인 지문은 여기서 한 번만 정한다 — 재개(_doc_gap_ext_roll_forward)는 이 값과 대조만 한다.
_doc_gap_ext_journal() { # request-sha
  local uf tag f base target arr='[]' impl_sha want_fz
  uf="$(jq -c '.unit_files' "$DOC_GAP_SCOPE_EXT_FILE")" || return 1
  tag="$(jq -r '.gap_tag' "$DOC_GAP_SCOPE_EXT_FILE")" || return 1
  while IFS= read -r f; do
    base="$(_doc_gap_file_sha "$f")" || return 1
    target="$(_doc_gap_ext_transform "$f" "$uf" | sha256_stdin)" || return 1
    arr="$(jq -c --arg p "$f" --arg b "$base" --arg t "$target" '. + [{path:$p, base_sha256:$b, approved_sha256:$t}]' <<< "$arr")" || return 1
  done < <(_doc_gap_ext_manifests)
  impl_sha="$(_doc_gap_file_sha "$CONTRACT_FILE")" || return 1
  want_fz="$(_doc_gap_ext_expected_frozen_hash "$uf")" || return 1
  [ -n "$want_fz" ] || return 1
  jq --argjson uf "$uf" --arg tag "$tag" --arg unit "$(doc_gap_field '.unit_id')" --arg req "$1" --arg dec "$(_doc_gap_answer_sha "$tag")" \
     --argjson m "$arr" --arg bfz "$(doc_gap_field '.manifests_hash')" --arg impl "$impl_sha" --arg afz "$want_fz" --arg now "$(date '+%FT%T%z')" \
     '.scope_extension={version:2, state:"APPLYING", gap_tag:$tag, unit_id:$unit, unit_files:$uf, added_files:([$uf[]] | add | unique),
        request_sha256:$req, decision_sha256:$dec, base_frozen_hash:$bfz, contract_sha256:$impl, approved_frozen_hash:$afz, manifests:$m, recorded_at:$now} | .updated_at=$now' \
     "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# APPLYING → APPLIED: 먼저 정본이 journal 때 그대로인지 보고(아니면 아무것도 쓰지 않고 2), 파일마다 적용 후 해시면 건너뛰고,
#   적용 전 해시면 다시 계산한 결과(적용 후 해시와 같아야 한다)로 tmp+mv, 그 밖이면 멈춘다(2). 끝에 지금 manifest 지문이 journal 의 approved_frozen_hash 와 같을 때만
#   APPLIED 로 표시한다 — 지금 상태로 새 승인 지문을 만들지 않는다.
_doc_gap_ext_roll_forward() {
  local uf n i f base target cur tmp want_impl want_fz
  uf="$(jq -c '.scope_extension.unit_files' "$DOC_GAP_RESUME")" || return 4
  n="$(jq '.scope_extension.manifests | length' "$DOC_GAP_RESUME")" || return 4
  [ "$n" -eq 4 ] || { DOC_GAP_EXT_DETAIL="scope_extension.manifests 기록이 온전하지 않다(항목 $n 개)"; return 2; }
  want_impl="$(doc_gap_field '.scope_extension.contract_sha256 // ""')" || return 4
  want_fz="$(doc_gap_field '.scope_extension.approved_frozen_hash // ""')" || return 4
  [ -n "$want_impl" ] && [ -n "$want_fz" ] \
    || { DOC_GAP_EXT_DETAIL="scope_extension 기록(APPLYING)에 정본 sha·예상 승인 지문이 없다 — 온전하지 않은 기록에 승인 지문을 새로 만들지 않는다. 체크포인트를 손으로 고치지 않는다 — 확장을 버리려면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
  [ "$(_doc_gap_file_sha "$CONTRACT_FILE")" = "$want_impl" ] \
    || { DOC_GAP_EXT_DETAIL="범위 확장을 기록(APPLYING)한 뒤 계약 정본이 바뀌었다 — 이어 적용하지 않는다(manifest 를 쓰지 않았고 새 승인 지문을 만들지 않는다). 정본을 기록 때 내용으로 되돌리고 재실행하거나, 새 구현 제안이면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 원복 없음"; return 2; }
  for ((i = 0; i < n; i++)); do
    f="$(jq -r --argjson i "$i" '.scope_extension.manifests[$i].path' "$DOC_GAP_RESUME")"
    base="$(jq -r --argjson i "$i" '.scope_extension.manifests[$i].base_sha256' "$DOC_GAP_RESUME")"
    target="$(jq -r --argjson i "$i" '.scope_extension.manifests[$i].approved_sha256' "$DOC_GAP_RESUME")"
    cur="$(_doc_gap_file_sha "$f")" || return 4
    [ "$cur" != "$target" ] || continue
    [ "$cur" = "$base" ] || { DOC_GAP_EXT_DETAIL="범위 확장 적용 도중 $f 가 적용 전(${base:0:12}…)도 적용 후(${target:0:12}…)도 아닌 내용(${cur:0:12}…)이 됐다 — 이어 쓰지 않는다(자동 원복 없음). 누가 바꿨는지 확인한 뒤 그 파일을 기록된 적용 전 또는 적용 후 내용으로 되돌리고 재실행하거나, 확장을 버리려면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
    tmp="$f.scope-ext.tmp"
    _doc_gap_ext_transform "$f" "$uf" > "$tmp" || { rm -f "$tmp"; return 4; }
    [ "$(_doc_gap_file_sha "$tmp")" = "$target" ] || { rm -f "$tmp"; DOC_GAP_EXT_DETAIL="$f 의 확장 결과가 기록된 적용 후 해시와 다르다(같은 입력의 결정적 변환이어야 한다) — 쓰지 않았다"; return 4; }
    mv "$tmp" "$f" || return 4
  done
  [ "$(_doc_gap_manifests_hash)" = "$want_fz" ] \
    || { DOC_GAP_EXT_DETAIL="범위 확장 적용 뒤 implementation-units.json·feature-scope.json 의 지문이 journal 에 기록된 예상 승인 지문과 다르다 — APPLIED 로 표시하지 않았다(새 승인 지문 없음). 적용 도중 그 파일을 바꿨는지 확인한 뒤 기록 때 내용으로 되돌리고 재실행"; return 2; }
  jq --arg now "$(date '+%FT%T%z')" '.scope_extension += {state:"APPLIED", applied_at:$now} | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME" || return 4
}
# manifest 를 고치기 전의 공통 전제 — 이 뒤의 해결 범위 검사(doc_gap_accept_precheck)가 멈출 상태라면 manifest·lock 을 먼저 바꾸지 않는다:
#   밑바탕 합의 유효 · 원장의 gap 시점까지 줄 그대로(append-only) · 승계된 확장 사슬 온전.
# 반환: 0 / 2 무효(DOC_GAP_EXT_DETAIL) / 4 밑바탕 무효(종전 precheck 와 같이 러너가 ENV_ERROR 로 멈춘다).
_doc_gap_ext_preconditions() {
  doc_gap_base_consensus_valid || { DOC_GAP_EXT_DETAIL="doc-gap-resume.json 의 밑바탕(impl consensus PASS 또는 impl 사용자 수리 USER_RESOLVED)이 유효하지 않다 — 범위 확장을 적용하지 않았다(체크포인트·consensus-impl.json·user-escalation-resume-impl.json 을 손으로 고치지 않는다)"; return 4; }
  _doc_gap_journal_prefix_ok \
    || { DOC_GAP_EXT_DETAIL="원장의 기존 줄(gap 기록 시점까지의 $(doc_gap_field '.journal_lines') 줄)이 수정·삭제됐다 — 해결 범위 밖 변경이라 범위 확장을 적용하지 않았다. 그 줄을 gap 시점 내용으로 되돌린 뒤 재실행"; return 2; }
  _doc_gap_ext_chain_ok || { DOC_GAP_EXT_DETAIL="승계된 범위 확장 기록(prior_scope_extensions)의 사슬이 이 체크포인트의 frozen 기준과 맞지 않는다 — 체크포인트를 손으로 고치지 않는다"; return 2; }
}
# WAITING_USER(답·approach 동기화·source tree 확인 뒤, 해결 범위 검사 전)에서 부른다.
# 반환: 0 적용됨(이번에 적용했거나 이미 APPLIED) / 1 요청 없음(아무것도 하지 않음) / 2 무효 / 3 외부 변경 / 4 기록·적용 실패·밑바탕 무효. 사유는 DOC_GAP_EXT_DETAIL.
doc_gap_scope_extension_apply() {
  local st req_sha="" rc=0
  DOC_GAP_EXT_DETAIL=""
  st="$(doc_gap_field '.scope_extension.state // ""')" || return 4
  if [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then req_sha="$(sha256_stdin < "$DOC_GAP_SCOPE_EXT_FILE")" || return 4; fi
  case "$st" in
    "")
      [ -n "$req_sha" ] || return 1
      _doc_gap_ext_preconditions || return $?
      _doc_gap_ext_validate "$DOC_GAP_SCOPE_EXT_FILE" || { rc=$?; [ "$rc" -ne 1 ] || rc=4; return "$rc"; }
      _doc_gap_ext_journal "$req_sha" || return 4;;
    APPLYING|APPLIED)
      if [ -n "$req_sha" ] && [ "$req_sha" != "$(doc_gap_field '.scope_extension.request_sha256 // ""')" ]; then
        DOC_GAP_EXT_DETAIL="이 체크포인트의 범위 확장은 이미 기록됐다($st, $(doc_gap_field '.scope_extension.gap_tag')) — 내용이 다른 새 요청($DOC_GAP_SCOPE_EXT_FILE)은 받지 않는다(한 체크포인트의 확장은 한 번). 그 요청 파일을 치우고 재실행하거나, 파일을 더 넣어야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"
        return 2
      fi;;
    *) DOC_GAP_EXT_DETAIL="알 수 없는 scope_extension.state: $st"; return 2;;
  esac
  # 승인 결속: 그 gap 의 답 줄이 기록 때와 같아야 한다(승인 뒤 결정이 바뀌었으면 그 확장은 다른 결정의 것이다)
  [ "$(_doc_gap_answer_sha "$(doc_gap_field '.scope_extension.gap_tag')")" = "$(doc_gap_field '.scope_extension.decision_sha256')" ] \
    || { DOC_GAP_EXT_DETAIL="범위 확장을 기록한 뒤 gap $(doc_gap_field '.scope_extension.gap_tag') 의 답(원장의 마지막 답 USER_DECISION)이 바뀌었다 — 승인된 결정이 아니다. 기록 뒤 붙인 답을 확인하고, 결정을 바꾸려면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
  # 경로 판정 재확인: 기록(APPLYING)·적용(APPLIED) 뒤 설정(검사 명령·targeted test·UNIT_CHECK_POLICY_PATHS·conventions·실행 중인 스킬)이나
  # 무시 규칙(.gitignore·.git/info/exclude)·디렉터리 여부가 바뀌어 추가 경로를 막아야 하면 이어 적용·요청 소비·수리를 하지 않는다 —
  # 최초 검증 때의 판정을 재개에 그대로 쓰지 않는다(manifest 부분 적용 상태에서도 같은 판정). 판정 자체가 실패하면(check-ignore 오류) 멈춘다(4).
  local pr
  pr="$(_doc_gap_ext_protected_reasons "$(doc_gap_field '.scope_extension.unit_files | tojson')")" || { DOC_GAP_EXT_DETAIL="범위 확장 재개 전 경로 판정 실패 — ${pr:-사유 없음}"; return 4; }
  [ -z "$pr" ] || { DOC_GAP_EXT_DETAIL="범위 확장을 기록($(doc_gap_field '.scope_extension.state'))한 뒤 다시 본 보호 판정에서 추가 경로가 막힌다 — $pr. 이어 적용·요청 소비·수리를 하지 않았다(manifest 는 지금 상태 그대로, 자동 원복 없음). 설정·무시 규칙(.gitignore·.git/info/exclude)을 기록 때로 되돌리고 재실행하거나, 그 파일을 범위에 둘 수 없으면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
  if [ "$(doc_gap_field '.scope_extension.state')" != APPLIED ]; then _doc_gap_ext_preconditions || return $?; _doc_gap_ext_roll_forward || return $?; fi
  if [ -n "$req_sha" ]; then mv "$DOC_GAP_SCOPE_EXT_FILE" "$WORK_DIR/doc-gap-scope-extension.used.$(date '+%Y%m%d-%H%M%S').json" || return 4; fi
  return 0
}
# 승계된 확장 기록의 사슬: 전부 APPLIED, [i].approved_frozen_hash == [i+1].base_frozen_hash, 마지막 approved == 이 체크포인트의 manifests_hash. 기록이 없으면 통과.
#   두 지문이 다르면 그 사이에 사용자가 승인한 계약 변경의 lock 재확정(RELOCK_PROJECTION)이 있을 때만 잇는다 — 러너가 그 적용 때 남긴
#   contract-change/applied/<계획 ID>/manifests-rebase.json 의 {before, after}(적용 전 manifest 지문 → 다음 워커 진입이 확정한 manifest 지문)를 따라
#   앞 지문에서 뒤 지문에 닿아야 한다(연달아 승인한 재확정은 기록을 차례로 건넌다). 기록의 계획 ID 는 적용 완료 기록(applied.jsonl)에 있어야 하고,
#   before == after 인 기록은 쓰지 않는다(순환은 방문한 지문 집합으로 끊는다). 과거 지문은 덮어쓰지 않는다.
_doc_gap_manifest_rebases() { # → [{plan_id, before, after}] (적용 완료 기록에 있고 after 가 채워진 것)
  local dir="$WORK_DIR/contract-change" f ids out
  ids="$(jq -r '.plan_id' "$dir/applied.jsonl" 2>/dev/null || true)"
  # 러너는 pipefail 로 돈다 — 루프의 마지막 검사 실패가 파이프 실패가 되지 않게 if 로 쓰고, 출력은 한 번만 낸다
  out="$(for f in "$dir"/applied/*/manifests-rebase.json; do if [ -f "$f" ]; then cat "$f"; fi; done | jq -cs --arg ids "$ids" \
    '($ids | split("\n")) as $ok | [.[] | select(type == "object" and (.after // "") != "" and ((.plan_id // "") as $p | $ok | index($p) != null))]' 2>/dev/null)" || out='[]'
  printf '%s' "${out:-[]}"
}
_doc_gap_ext_chain_ok() {
  jq -e --argjson rb "$(_doc_gap_manifest_rebases)" '
    ([$rb[] | select(.before != .after)]) as $e
    | def reach($a): reduce range(0; ($e | length) + 1) as $_ ([$a]; . as $s | ($s + [$e[] | .before as $x | select($s | index($x) != null) | .after]) | unique);
      def link($a; $b): $a == $b or (reach($a) | index($b) != null);
    (.prior_scope_extensions // []) as $p
    | if ($p | length) == 0 then true
      else all($p[]; .state == "APPLIED")
        and all(range(0; ($p | length) - 1); link($p[.].approved_frozen_hash; $p[. + 1].base_frozen_hash))
        and link($p[-1].approved_frozen_hash; .manifests_hash) end' "$DOC_GAP_RESUME" >/dev/null 2>&1
}
# 다음 gap 체크포인트로 넘길 확장 기록(JSON 배열): 기존 prior_scope_extensions + 지금 체크포인트의 APPLIED 확장(그 해결 지문·gap tag 와 함께).
_doc_gap_ext_carry_prior() {
  jq -c '(.prior_scope_extensions // []) + (if (.scope_extension.state // "") == "APPLIED"
    then [.scope_extension + {resolved_impl_fingerprint, gap_tags:[.gaps[].tag], origin_unit_id:.unit_id}] else [] end)' "$DOC_GAP_RESUME"
}
# 해결 사슬이 끊긴 체크포인트(SUPERSEDED 등)에서 넘길 확장: 적용 확장 가운데 모든 경로가 지금 feature-scope lock 에 있고, 구현 단위 lock 이 있으면
#   그 경로가 같은 unit 의 scope 에도 그대로 있는 것(lock 이 없으면 없음) — 새 범위에 그대로 귀속된 승인만 넘긴다
_doc_gap_ext_carry_locked() {
  [ -f "$FEATURE_SCOPE_LOCK" ] || { printf '[]'; return 0; }
  local units='null'; [ ! -f "$UNITS_MANIFEST_LOCK" ] || units="$(cat "$UNITS_MANIFEST_LOCK")"
  _doc_gap_ext_carry_prior | jq -c --slurpfile lock "$FEATURE_SCOPE_LOCK" --argjson um "$units" '($lock[0].files // []) as $l
    | [.[] | select(all(.unit_files | to_entries[]; .key as $u | all(.value[]; . as $p | ($l | index($p) != null)
        and ($um == null or any($um.units[]; .id == $u and ((.scope.files // []) | index($p) != null))))))]'
}
# 사용자 안내(중단 사유에 덧붙인다): unit 워커 gap 일 때만 요청 파일 형식과 이 체크포인트의 값을 낸다. 그 밖에는 빈 출력.
doc_gap_scope_extension_hint() {
  [ -f "$DOC_GAP_RESUME" ] && [ "$(doc_gap_field '.origin // ""')" = worker ] && [ -n "$(doc_gap_field '.unit_id // ""')" ] || return 0
  # 확장 요청 때 거부될 경로는 사용자에게 선택지로 내기 전에 알린다
  local p why barred=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    why="$(_doc_gap_ext_protected_why "$p" 2>/dev/null)" || why=""
    [ -z "$why" ] || barred="$barred${barred:+, }$p($why)"
  done < <(jq -r --slurpfile s "$WORK_DIR/units/$(doc_gap_field '.unit_id')/scope.json" '[.gaps[].paths[]?] | unique - $s[0].files | .[]' "$DOC_GAP_RESUME" 2>/dev/null)
  [ -z "$barred" ] || printf ' [범위 확장 불가] 이 gap 의 경로 가운데 %s 는 승인해도 unit scope 에 더할 수 없다 — 범위 확장을 선택지로 내지 않는다. 그 파일의 변경이 꼭 필요하면 사용자가 직접 고치거나, 그 변경을 요구하는 계약 조항을 바꾼다.' "$barred"
  printf ' 결정이 이 unit scope 밖 파일(설정·인접 코드 등)을 요구하면 implementation-units.json·feature-scope.json 을 직접 고치지 않는다 — 사용자에게 추가할 정확한 파일 목록을 확인받아 ① 요청 파일 %s 에 {"version":%s,"gap_tag":"<위 key>","gap_impl_fingerprint":"%s","unit_files":{"%s":["<저장소 상대 경로>"]}} 를 쓰고(진행 흔적 없는 뒤 unit 도 키로 지정 가능) ② 아래 입력의 그 gap 항목에 같은 목록을 "scope_extension":[{"unit":"%s","paths":["<저장소 상대 경로>"]}] 로 더해 --record-decision 으로 기록한 뒤 ③ approach DEC 를 반영하고 재실행한다(러너가 검증·적용 — 파일 추가만, 승인 목록과 요청이 다르면 기록도 적용도 하지 않는다, 검증자·디자이너·impl 재합의 없음). %s' \
    "$DOC_GAP_SCOPE_EXT_FILE" "$DOC_GAP_SCOPE_EXT_VERSION" "$(doc_gap_field '.gap_impl_fingerprint')" "$(doc_gap_field '.unit_id')" "$(doc_gap_field '.unit_id')" "$(decision_record_guide DOC_GAP)"
}
