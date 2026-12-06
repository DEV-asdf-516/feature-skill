#!/usr/bin/env bash
# =============================================================
# feature 파이프라인 설치/업데이트 스크립트
# 사용법: ./install.sh [--allow-inflight] /path/to/target-project
#
# 원칙:
#  - 대상의 기존 settings.json / .codex/hooks.json 은 절대 수정하지 않는다.
#    누락된 hook 항목은 감지해서 "추가해야 할 내용"만 출력한다.
#  - config.sh 는 사용자 설정 전용이라 보존한다. 새 버전과 다르면 config.sh.new 를 참고용으로만 둔다(병합 불필요).
#    그 밖의 프로젝트별 편집 파일(core_rules.md)은 보존하고, 새 버전과 다르면 <파일>.new 로 옆에 두고 병합을 안내한다.
#  - 스킬 코드(scripts/ — 런타임 모듈 scripts/lib/ 포함, prompts/, schemas/, references/, SKILL.md, 훅 스크립트)는 갱신한다.
# =============================================================
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_ROOT=""
ALLOW_INFLIGHT=0
for install_arg in "$@"; do
  case "$install_arg" in
    --allow-inflight) ALLOW_INFLIGHT=1 ;;
    -*) echo "[FAIL] 알 수 없는 옵션: $install_arg (사용법: ./install.sh [--allow-inflight] /path/to/target-project)" >&2; exit 1 ;;
    *) [ -z "$TARGET_ROOT" ] || { echo "[FAIL] 대상 경로는 하나만 받는다" >&2; exit 1; }; TARGET_ROOT="$install_arg" ;;
  esac
done

[ -n "$TARGET_ROOT" ] || { echo "사용법: ./install.sh [--allow-inflight] /path/to/target-project" >&2; exit 1; }
[ -d "$TARGET_ROOT" ] || { echo "[FAIL] 대상 디렉터리 없음: $TARGET_ROOT" >&2; exit 1; }
TARGET_ROOT="$(cd "$TARGET_ROOT" && pwd)"
git -C "$TARGET_ROOT" rev-parse --show-toplevel >/dev/null 2>&1 \
  || { echo "[FAIL] 대상이 git 저장소가 아님: $TARGET_ROOT" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "[FAIL] jq 미설치 (hook 항목 검사에 필요)." >&2; exit 1; }
[ "$SOURCE_ROOT" != "$TARGET_ROOT" ] || { echo "[FAIL] 소스 저장소 자신에게는 설치할 수 없음." >&2; exit 1; }

manual_steps=0

# 사용자 편집 파일 설치: 없으면 복사, 있는데 내용이 다르면 .new 로 두고 병합 안내
install_user_editable() {
  local source_file="$1" target_file="$2"
  if [ ! -f "$target_file" ]; then
    cp "$source_file" "$target_file"
    echo "[OK] 생성: $target_file"
  elif ! cmp -s "$source_file" "$target_file"; then
    cp "$source_file" "$target_file.new"
    echo "[WARN] 기존 파일 보존: $target_file"
    echo "       새 버전을 $target_file.new 로 복사함. diff 확인 후 직접 병합하세요."
    manual_steps=1
  fi
}

# ---------- 0. config.sh 소유권 분류 (활성 코드를 바꾸기 전에 중단 판단) ----------
# config.sh 는 사용자 설정 전용이다. 런타임 함수(scripts/lib/ 모듈이 정의하는 이름)의 정의나 런타임 소유 대입(계약·포맷 버전 상수, PROJECT_ROOT·FEATURE_SKILL_DIR)이 있으면 분리 이전 설치라
# 새 scripts/ 와 구 config.sh 본문이 섞인다(혼합 설치). 판정은 소스 저장소의 scripts/lib/config-layout.sh 로 한다 — 대상 런타임은 로드하지 않는다.
TARGET_SKILL_DIR="$TARGET_ROOT/.claude/skills/feature"
SOURCE_CONFIG="$SOURCE_ROOT/.claude/skills/feature/config.sh"
TARGET_CONFIG="$TARGET_SKILL_DIR/config.sh"
SOURCE_CONFIG_LAYOUT="$SOURCE_ROOT/.claude/skills/feature/scripts/lib/config-layout.sh"
[ -f "$SOURCE_CONFIG_LAYOUT" ] \
  || { echo "[FAIL] 소스 불완전: $SOURCE_CONFIG_LAYOUT 없음 — 소스 저장소를 온전히 받은 뒤 다시 실행하세요. (활성 코드는 변경하지 않았음)" >&2; exit 1; }
source "$SOURCE_CONFIG_LAYOUT"
if [ -f "$TARGET_CONFIG" ]; then
  layout_rc=0; layout_lines="$(feature_config_runtime_lines "$TARGET_CONFIG")" || layout_rc=$?
  case "$layout_rc" in
    0) ;;
    1)
      # 이관 템플릿: 소스 config.sh 그대로다. 사용자 파일의 줄은 해석·복사하지 않는다.
      # backend 줄이 없는 기존 설정도 legacy 로 고정하지 않는다 — 줄이 없거나 빈 값이면 런타임이 native / app_server 로 실행한다.
      cp "$SOURCE_CONFIG" "$TARGET_CONFIG.new"
      {
        echo "[FAIL] 기존 $TARGET_CONFIG 에 런타임 소유 줄이 있다(분리 이전 설정 — 혼합 설치 방지). 활성 코드는 변경하지 않았음."
        echo "       위반 줄(줄번호:내용, 최대 20줄):"
        printf '%s\n' "$layout_lines" | sed -n '1,20p' | sed 's/^/         /'
        echo "       ① 진행 중인 피처를 먼저 마치거나 수리하세요: 미수용 native 요청(.agent-work/native-agent/pending.json)은 새 런타임이 NATIVE_STALE_REQUEST 로 거부합니다."
        echo "          완료 불명 Codex App Server turn 은 'bash $TARGET_SKILL_DIR/scripts/codex-app-server.sh status' 로 확인하세요. 실행 중인 러너가 있으면 설치하지 마세요."
        echo "       ② 백업: cp $TARGET_CONFIG $TARGET_CONFIG.pre-runtime-split"
        echo "       ③ 이관(둘 중 하나):"
        echo "          (i)  $TARGET_CONFIG.new 를 새 config.sh 로 삼고 기존 사용자 값(모델·effort·CLI·backend·명령·한도·경로·알림·환경 변수 표현식)을 그대로 옮긴다"
        echo "          (ii) 기존 config.sh 에서 위반 줄('# 헬퍼' 구분선 이하 전부, 검증자·리뷰어 계약 버전·체크포인트 포맷 버전 블록, PROJECT_ROOT·FEATURE_SKILL_DIR 두 줄)을 지운다"
        echo "       ④ 이관한 뒤 install.sh 를 다시 실행하세요(README '설치' 의 '구 설치 이관'). 판정을 통과할 때까지 활성 코드는 바뀌지 않습니다."
      } >&2
      exit 1
      ;;
    *) echo "[FAIL] 대상 config.sh 를 읽을 수 없음: $TARGET_CONFIG (활성 코드는 변경하지 않았음)" >&2; exit 1 ;;
  esac
fi

# ---------- 0b. 진행 중 작업 사전 검사 (활성 코드를 바꾸기 전에 중단 판단) ----------
# 미수용 native 요청(pending.json)이 남은 채 스킬을 바꾸면, Agent 가 다 돈 뒤 수용 단계에서 스킬 지문이 달라 NATIVE_STALE_REQUEST 로 거부되고
# 그 결과는 되살릴 수 없다(원복 → discard → 재실행). 살아 있는 러너도 실행 도중 스크립트가 바뀐다. 둘 다 설치 전에 멈춘다.
# 피처 worktree 에서 도는 러너는 그 worktree 의 WORK_DIR 에 요청·락을 두므로 대상 저장소의 worktree 전부를 본다.
# WORK_DIR 은 대상 config.sh 를 로더(scripts/lib/bootstrap.sh)가 config.sh 를 읽기 직전과 같은 상태(PROJECT_ROOT·FEATURE_SKILL_DIR 정의, cwd = 대상 루트,
# set -e)에서 읽은 값이다 — 런타임 모듈은 로드하지 않는다. 러너는 worktree 안에서도 원본 스킬의 config.sh 를 쓰므로(feature-run.sh 재바인딩) 이 값 하나를 모든 worktree 에 적용한다.
# 검사 자체가 실패하면(설정 평가 실패·worktree 목록 실패) --allow-inflight 와 무관하게 멈춘다 — 그 옵션은 '찾은' 작업만 넘긴다.
# 한계: 사전 검사일 뿐 락이 아니다. 검사 직후 시작한 러너는 막지 못한다 — 설치 중에는 러너를 시작하지 않는다.
inflight_check_fail() {
  echo "[FAIL] 진행 중 작업 사전 검사 실패: $1 — 활성 코드는 변경하지 않았음. 원인을 고친 뒤 다시 실행하세요(--allow-inflight 로 넘길 수 없음)." >&2
  exit 1
}
inflight_work_dir=""
if [ -f "$TARGET_CONFIG" ]; then
  inflight_work_dir="$(cd "$TARGET_ROOT" && env -u WORK_DIR -u BASH_ENV -u ENV -u FEATURE_PROJECT_ROOT bash -c 'set -e; PROJECT_ROOT="$2"; FEATURE_SKILL_DIR="$3"; source "$1" >/dev/null; printf "%s" "${WORK_DIR:-}"' _ "$TARGET_CONFIG" "$TARGET_ROOT" "$TARGET_SKILL_DIR" </dev/null)" \
    || inflight_check_fail "$TARGET_CONFIG 에서 WORK_DIR 를 평가하지 못함(위 오류 참고)"
fi
# 빈 값이면 런타임은 설정 가드에서 멈추므로 그 설정으로 생긴 작업은 없다 — 기본 위치만 본다
[ -n "$inflight_work_dir" ] || inflight_work_dir=".agent-work"
inflight_trees_file="$(mktemp "${TMPDIR:-/tmp}/feature-install-worktrees.XXXXXX")" || inflight_check_fail "임시 파일 생성 실패"
git -C "$TARGET_ROOT" worktree list --porcelain -z > "$inflight_trees_file" \
  || { rm -f "$inflight_trees_file"; inflight_check_fail "git worktree list 실패"; }
inflight_found=""
inflight_tree_count=0
while IFS= read -r -d '' inflight_record; do
  case "$inflight_record" in "worktree "*) ;; *) continue ;; esac
  inflight_tree="${inflight_record#worktree }"
  inflight_tree_count=$((inflight_tree_count + 1))
  [ -d "$inflight_tree" ] || continue
  case "$inflight_work_dir" in /*) inflight_dir="$inflight_work_dir" ;; *) inflight_dir="$inflight_tree/$inflight_work_dir" ;; esac
  inflight_pending="$inflight_dir/native-agent/pending.json"
  if [ -f "$inflight_pending" ]; then
    inflight_found="${inflight_found}         - 미수용 native 요청: $inflight_pending ($(jq -r '"request_id=" + (.request_id // "?") + " role=" + (.role // "?") + " created_at=" + (.created_at // "?")' "$inflight_pending" 2>/dev/null || echo '읽기 실패'))"$'\n'
  fi
  inflight_lock_pid=""
  [ -f "$inflight_dir/.runner.lock/pid" ] && IFS= read -r inflight_lock_pid < "$inflight_dir/.runner.lock/pid" || true
  case "$inflight_lock_pid" in
    ''|*[!0-9]*) ;;
    *) kill -0 "$inflight_lock_pid" 2>/dev/null && inflight_found="${inflight_found}         - 실행 중인 러너: pid $inflight_lock_pid ($inflight_dir/.runner.lock)"$'\n' ;;
  esac
done < "$inflight_trees_file"
rm -f "$inflight_trees_file"
[ "$inflight_tree_count" -gt 0 ] || inflight_check_fail "git worktree list 가 worktree 를 하나도 돌려주지 않음"
if [ -n "$inflight_found" ]; then
  if [ "$ALLOW_INFLIGHT" = 1 ]; then
    echo "[WARN] 진행 중 작업이 있지만 --allow-inflight 로 설치를 계속한다 — 아래 요청은 새 런타임이 NATIVE_STALE_REQUEST 로 거부한다:" >&2
    printf '%s' "$inflight_found" >&2
  else
    {
      echo "[FAIL] 대상에 진행 중인 피처 작업이 있다. 활성 코드는 변경하지 않았음."
      printf '%s' "$inflight_found"
      echo "       지금 스킬을 바꾸면 도는 중인 Agent 의 결과가 스킬 지문 불일치(NATIVE_STALE_REQUEST)로 거부되고, 원복 → discard → 재실행 말고는 복구할 길이 없다."
      echo "       ① 그 피처를 마치거나(결과 수용까지) 멈춘 뒤 다시 설치하세요. 버릴 요청이면 사용자 승인 뒤 native-agent-bridge.sh discard <request_id> (작업 트리가 호출 전 상태일 때만)."
      echo "       ② 거부를 감수하고 설치하려면: ./install.sh --allow-inflight $TARGET_ROOT"
    } >&2
    exit 1
  fi
fi

# ---------- 1. 스킬 본체 (config.sh 는 사용자 편집 파일로 별도 처리) ----------
# 스테이징 후 교체 — 복사 실패(소스 누락·디스크 부족)가 기존 설치를 파괴하지 않게 한다
mkdir -p "$TARGET_SKILL_DIR"
trap 'rm -rf "$TARGET_SKILL_DIR"/.install-stage-* 2>/dev/null' EXIT
# 1단계: 항목 전부 스테이징 성공 후에만 2단계 교체 시작 (혼합 버전 방지)
# references/ 는 SKILL.md 가 분기 직전에 읽으라고 가리키는 상세 지침이다 — SKILL.md 만 새 버전이고 references/ 가 없거나 일부만 있으면
# 오케스트레이터가 요약만으로 진행하게 되므로 같은 스테이징 단위로 묶는다(구버전 설치의 업데이트에서는 references/ 가 새로 생긴다).
# agents/ 는 native Agent 정의 템플릿이다(scripts/native-agent-bridge.sh 가 config.sh 의 모델·effort 로 렌더링해 .claude/agents/ 에 쓴다) — 브리지와 같은 스테이징 단위다.
# templates/ 는 피처 계약 초안 템플릿(feature-contract.toon)이다. vendored TOON codec(scripts/vendor/toon/)은 scripts/ 와 함께 복사된다.
SKILL_ENTRIES="SKILL.md prompts schemas scripts references agents templates"
for skill_entry in $SKILL_ENTRIES; do
  stage_path="$TARGET_SKILL_DIR/.install-stage-$skill_entry"
  rm -rf "$stage_path"
  [ -e "$SOURCE_ROOT/.claude/skills/feature/$skill_entry" ] \
    || { echo "[FAIL] 소스에 스킬 항목 없음: .claude/skills/feature/$skill_entry — 설치하지 않음(활성 코드는 변경하지 않았음)" >&2; exit 1; }
  cp -R "$SOURCE_ROOT/.claude/skills/feature/$skill_entry" "$stage_path"
done
# 교체 전 완전성 검사: 스테이징된 SKILL.md 가 언급하는 references/<이름>.md 가 스테이징된 references/ 에 전부(비어 있지 않게) 있어야 한다.
# 하나라도 없으면 상세 지침이 누락된 설치이므로 교체하지 않고 실패한다 — 성공 메시지를 내지 않는다.
missing_references=""
for reference_name in $(grep -oE 'references/[A-Za-z0-9._-]+\.md' "$TARGET_SKILL_DIR/.install-stage-SKILL.md" | sort -u); do
  [ -s "$TARGET_SKILL_DIR/.install-stage-references/${reference_name#references/}" ] || missing_references="$missing_references $reference_name"
done
if [ -n "$missing_references" ]; then
  echo "[FAIL] SKILL.md 가 참조하는 상세 지침 문서가 소스에 없음:$missing_references" >&2
  echo "       참조 문서 없이 SKILL.md 만 설치하면 오케스트레이터가 요약만으로 진행한다. 소스 저장소를 온전히 받은 뒤 다시 실행하세요. (활성 코드는 변경하지 않았음)" >&2
  exit 1
fi
[ -n "$(grep -oE 'references/[A-Za-z0-9._-]+\.md' "$TARGET_SKILL_DIR/.install-stage-SKILL.md")" ] \
  || { echo "[FAIL] 소스 SKILL.md 가 references/ 문서를 하나도 가리키지 않음 — 진입 문서와 참조 문서의 버전이 맞지 않는다. (활성 코드는 변경하지 않았음)" >&2; exit 1; }
# 교체 전 vendored TOON codec 무결성: 스테이징된 toon.mjs·LICENSE 의 sha256 이 VENDOR.json 과 같아야 한다(러너 G0 의 CONTRACT_CODEC_INTEGRITY 와 같은 기준).
# 설치기는 러너 모듈을 로드하지 않으므로 같은 대조를 여기서 한다. 불일치면 교체하지 않는다.
vendor_stage="$TARGET_SKILL_DIR/.install-stage-scripts/vendor/toon"
for vendor_file in toon.mjs LICENSE; do
  vendor_want="$(jq -r --arg f "$vendor_file" '.files[$f] // empty' "$vendor_stage/VENDOR.json" 2>/dev/null)" || vendor_want=""
  vendor_got=""
  [ ! -f "$vendor_stage/$vendor_file" ] || vendor_got="$({ if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } < "$vendor_stage/$vendor_file" | awk '{print $1}')"
  [ -n "$vendor_want" ] && [ "$vendor_got" = "$vendor_want" ] || {
    echo "[FAIL] vendored TOON codec 무결성 불일치: scripts/vendor/toon/$vendor_file sha256 '${vendor_got:-없음}' ≠ VENDOR.json '${vendor_want:-없음}' — 소스 저장소를 온전히 받은 뒤 다시 실행하세요. (활성 코드는 변경하지 않았음)" >&2
    exit 1
  }
done
for skill_entry in $SKILL_ENTRIES; do
  rm -rf "$TARGET_SKILL_DIR/${skill_entry:?}"
  mv "$TARGET_SKILL_DIR/.install-stage-$skill_entry" "$TARGET_SKILL_DIR/$skill_entry"
done
chmod +x "$TARGET_SKILL_DIR/scripts/"*.sh
echo "[OK] 스킬 코드 갱신: $TARGET_SKILL_DIR (SKILL.md, prompts/, schemas/, scripts/, references/, agents/, templates/)"
# config.sh: 사용자 설정 전용(0단계 통과)이라 보존한다. 런타임은 위 scripts/(scripts/lib/)로 이미 갱신됐으므로 병합이 필요 없다 — manual_steps 로 세지 않는다.
if [ ! -f "$TARGET_CONFIG" ]; then
  cp "$SOURCE_CONFIG" "$TARGET_CONFIG"
  echo "[OK] 생성: $TARGET_CONFIG"
elif ! cmp -s "$SOURCE_CONFIG" "$TARGET_CONFIG"; then
  cp "$SOURCE_CONFIG" "$TARGET_CONFIG.new"
  echo "[INFO] 기존 설정 보존: $TARGET_CONFIG — 사용자 설정 전용 파일이라 병합할 필요가 없습니다(없는 선택 설정은 미설정으로 동작)."
  echo "       $TARGET_CONFIG.new 는 새 설정 항목의 설명·기본값 참고용입니다."
fi
# 선택 설정 안내: 보존된 기존 config.sh 에 프로젝트 빠른 검사 설정 줄이 없으면(이 기능 이전의 설치) 미설정으로 그대로 동작한다.
# 헬퍼는 scripts/fast-check.sh 에 있어 config.sh 본문 병합이 필요 없다(런타임 계약 표식 불변) — 필수 작업이 아니므로 manual_steps 로 세지 않는다.
if ! grep -q '^FAST_CHECK_CMD=' "$TARGET_SKILL_DIR/config.sh"; then
  echo "[INFO] 선택 기능 '프로젝트 빠른 검사' 미설정: $TARGET_SKILL_DIR/config.sh 에 FAST_CHECK_CMD 줄이 없습니다 — 지금 그대로 동작합니다(리뷰 전 검사 생략, 기존 설정 변경 없음)."
  echo "       쓰려면 config.sh.new 의 '프로젝트 빠른 검사 (선택)' 블록(FAST_CHECK_CMD / FAST_CHECK_TIMEOUT_SEC)을 사용자 설정 영역에 옮겨 적으세요. 진행 중인 피처가 없을 때 켭니다. (README '프로젝트 빠른 검사')"
fi
# 같은 방식의 선택 설정 둘(Unit 정적 검사·위험도별 추가 검증): 헬퍼는 scripts/fast-check.sh 에 있어 줄이 없어도 미설정으로 그대로 동작한다(런타임 계약 표식 불변, 필수 작업 아님).
if ! grep -q '^UNIT_CHECK_CMD=' "$TARGET_SKILL_DIR/config.sh" || ! grep -q '^RISK_VERIFY_CMD=' "$TARGET_SKILL_DIR/config.sh"; then
  echo "[INFO] 선택 기능 'Unit 정적 검사'·'위험도별 추가 검증' 미설정: $TARGET_SKILL_DIR/config.sh 에 UNIT_CHECK_CMD / RISK_VERIFY_CMD 줄이 없습니다 — 지금 그대로 동작합니다(검사 생략, 기존 설정 변경 없음)."
  echo "       쓰려면 config.sh.new 의 'Unit 정적 검사 (선택)'·'위험도별 추가 검증 (선택)' 블록을 사용자 설정 영역에 옮겨 적으세요. (README '검증 게이트')"
fi

# ---------- 2. Claude 훅 스크립트 + core_rules.md ----------
# 훅 스크립트도 프로젝트별로 커스터마이즈될 수 있어 기존 파일은 보존한다.
# 대상에 이 파이프라인 외의 훅이 있어도 일절 건드리지 않는다 (지정 파일만 다룸).
TARGET_CLAUDE_HOOKS="$TARGET_ROOT/.claude/hooks"
mkdir -p "$TARGET_CLAUDE_HOOKS"
# compact_recovery.sh: SessionStart(compact) — 컨텍스트 압축 직후 스킬 참조 문서·conventions 재확인 지침(inject_conventions.sh 의 세션당 1회 정책 보완)
# feature_native_agent.sh: native Agent 인계의 dispatch 검증·프롬프트 주입(PreToolUse)·원문 결과 캡처(SubagentStop). CLAUDE_BACKEND=native 일 때 필수다.
for hook_script in inject_conventions.sh pre_bash_guard.sh compact_recovery.sh feature_native_agent.sh; do
  install_user_editable "$SOURCE_ROOT/.claude/hooks/$hook_script" "$TARGET_CLAUDE_HOOKS/$hook_script"
done
# 마이그레이션: 옛 inject_conventions.sh 는 매 UserPromptSubmit 마다 conventions.md 전체를 주입하고 파이프라인 child Claude 에도
# 중복 주입했다. 보존된 훅에 세션당 1회·child 제외 로직(FEATURE_ROLE_CHILD)이 없으면 .new 로 교체를 안내한다.
if ! grep -q 'FEATURE_ROLE_CHILD' "$TARGET_CLAUDE_HOOKS/inject_conventions.sh"; then
  echo "[WARN] $TARGET_CLAUDE_HOOKS/inject_conventions.sh 가 구버전(매 턴 주입)입니다."
  echo "       매 턴·child Claude 중복 주입으로 cache read 가 커집니다. $TARGET_CLAUDE_HOOKS/inject_conventions.sh.new 로 교체하세요"
  echo "       (커스터마이즈가 없다면 그대로 덮어써도 됩니다: 세션당 1회 주입 + FEATURE_ROLE_CHILD=1 이면 미주입)."
  manual_steps=1
fi
chmod +x "$TARGET_CLAUDE_HOOKS/compact_recovery.sh" "$TARGET_CLAUDE_HOOKS/feature_native_agent.sh"
install_user_editable "$SOURCE_ROOT/.claude/hooks/core_rules.md" "$TARGET_CLAUDE_HOOKS/core_rules.md"

# ---------- 3. .claude/settings.json — 없으면 복사, 있으면 검사만 ----------
TARGET_SETTINGS="$TARGET_ROOT/.claude/settings.json"
if [ ! -f "$TARGET_SETTINGS" ]; then
  cp "$SOURCE_ROOT/.claude/settings.json" "$TARGET_SETTINGS"
  echo "[OK] 생성: $TARGET_SETTINGS"
else
  if jq -e '[.hooks.UserPromptSubmit[]?.hooks[]? | select(.type == "command" and (.command | endswith("/.claude/hooks/inject_core_rules.sh")))] | length > 0' \
      "$TARGET_SETTINGS" >/dev/null; then
    echo "[WARN] $TARGET_SETTINGS 에 레거시 inject_core_rules.sh가 등록돼 있습니다."
    echo "       해당 항목을 inject_conventions.sh로 교체해야 core_rules.md가 워커에게만 주입됩니다."
    manual_steps=1
  fi
  # 이벤트 + 실제 command 문자열이 소스와 정확히 일치해야 등록으로 인정
  # (contains 검사는 "echo disabled ...guard.sh" 같은 비활성 문자열도 통과시킨다)
  # SessionStart:compact_recovery.sh — 미등록이면 압축 뒤 복구 지침이 주입되지 않는다. 조용히 정상으로 보고하지 않고 추가할 항목을 출력한다.
  # feature_native_agent.sh 세 이벤트 — 하나라도 빠지면 native 요청이 dispatch 되지 않거나(PreToolUse) 실행이 확인되지 않거나(PostToolUse — DISPATCHING 에 머문다) 결과가 캡처되지 않는다(SubagentStop). 러너는 그 경우 CLI 로 대체하지 않고 대기·중단한다.
  for hook_entry in "UserPromptSubmit:inject_conventions.sh" "PreToolUse:pre_bash_guard.sh" "SessionStart:compact_recovery.sh" \
      "PreToolUse:feature_native_agent.sh" "PostToolUse:feature_native_agent.sh" "SubagentStop:feature_native_agent.sh"; do
    hook_event="${hook_entry%%:*}"; hook_script="${hook_entry#*:}"
    # 같은 이벤트에 훅이 여러 개일 수 있으므로 스크립트 이름으로 해당 항목 하나만 고른다(여러 줄 비교로 항상 실패하던 버그 수정).
    expected_command="$(jq -r --arg event "$hook_event" --arg script "/$hook_script" \
      '[.hooks[$event][].hooks[] | select(.type == "command" and (.command | endswith($script))) | .command][0]' "$SOURCE_ROOT/.claude/settings.json")"
    # 소스가 matcher 를 지정한 훅은 대상의 matcher 도 그 값을 포함해야 한다("a|b" 대안 목록 허용, 소스에 matcher 가 없으면 검사하지 않는다). command 만 보면 compact_recovery.sh 가
    # "matcher": "startup" 으로 잘못 등록돼도 정상으로 판정된다 — 그 훅은 압축 뒤에 실행되지 않는다.
    expected_matcher="$(jq -r --arg event "$hook_event" --arg script "/$hook_script" \
      '[.hooks[$event][] | select(any(.hooks[]; .type == "command" and (.command | endswith($script)))) | (.matcher // "")][0]' "$SOURCE_ROOT/.claude/settings.json")"
    if ! jq -e --arg event "$hook_event" --arg cmd "$expected_command" --arg matcher "$expected_matcher" \
        '[.hooks[$event][]? | select($matcher == "" or ((.matcher // "") | split("|") | index($matcher) != null)) | .hooks[]? | select(.type == "command" and .command == $cmd)] | length > 0' \
        "$TARGET_SETTINGS" >/dev/null; then
      if jq -e --arg event "$hook_event" --arg cmd "$expected_command" \
          '[.hooks[$event][]?.hooks[]? | select(.type == "command" and .command == $cmd)] | length > 0' "$TARGET_SETTINGS" >/dev/null; then
        echo "[WARN] $TARGET_SETTINGS 의 $hook_event 에 $hook_script 가 있지만 matcher 가 \"$expected_matcher\" 가 아닙니다. 아래와 같은 matcher 로 고치세요:"
      else
        echo "[WARN] $TARGET_SETTINGS 의 $hook_event 에 $hook_script 미등록. 아래를 hooks 에 직접 추가하세요:"
      fi
      jq --arg event "$hook_event" --arg script "/$hook_script" \
        '{hooks: {($event): [.hooks[$event][] | select(any(.hooks[]; .type == "command" and (.command | endswith($script))))]}}' "$SOURCE_ROOT/.claude/settings.json"
      manual_steps=1
    fi
  done
fi

# ---------- 3.5 native Agent 정의 (.claude/agents/feature-<역할>.md) ----------
# 정의 파일은 설치 때 config.sh 의 model·effort 로 미리 만든다(native 로 라우팅되는 역할 전부 — 관리 표식이 있는 파일만 갱신).
# Claude Code 는 세션을 시작할 때 .claude/agents/ 를 읽는다. 역할을 처음 부르는 순간에 만든 정의는 이미 떠 있는 세션이 등록하지 못해
# 'Agent type … not found' 로 돌아올 수 있고, 그 dispatch 는 실행 여부 불명(DISPATCHING)으로 남는다. 러너는 피처 실행 시작·요청 발행 직전에 같은 함수로
# 다시 대조하고, 메인 세션이 그 정의를 등록했다는 증거가 없으면 요청을 만들지 않고 NATIVE_AGENT_RESTART_REQUIRED 로 멈춘다.
# 같은 이름의 사용자 파일(관리 표식 없음)이 이미 있으면 덮어쓰지 않는다(러너도 멈춘다) — 여기서 미리 알린다.
for agent_template in "$TARGET_SKILL_DIR"/agents/feature-*.md; do
  agent_target="$TARGET_ROOT/.claude/agents/$(basename "$agent_template")"
  if [ -f "$agent_target" ] && ! grep -q 'managed-by: feature-skill native-agent' "$agent_target"; then
    echo "[WARN] $agent_target 는 이 스킬이 관리하는 파일이 아닙니다(관리 표식 없음). CLAUDE_BACKEND=native 로 쓰려면 다른 이름으로 옮기세요 — 러너는 덮어쓰지 않고 중단합니다."
    manual_steps=1
  fi
done
# backend 는 설치기가 config.sh 의 문자열로 판정하지 않는다. 항상 prepare-agents 를 부르고, 그 명령이 로더로 config.sh 를 읽은 실제 값(따옴표·export·
# 환경 변수 표현식을 평가한 결과)으로 역할마다 판정한다 — native 로 라우팅되는 역할이 없으면(CLAUDE_BACKEND="legacy_cli" 명시 등) 아무것도 쓰지 않는다.
# TEST_CMD/LINT_CMD 의 CHANGE_ME 는 막지 않는다(이 명령은 프로젝트 명령을 실행하지 않는다).
# 대상 프로젝트 루트에서 실행하고, 이 설치기를 부른 쪽(다른 프로젝트의 Claude Code 세션 등)의 변수는 넘기지 않는다:
#   FEATURE_PROJECT_ROOT·FEATURE_ORIGIN_ROOT·FEATURE_NATIVE_AGENTS_DIR(프로젝트 루트·정의 위치 재지정), FEATURE_CONFIG_QUERY_ONLY_PID(설정 가드 예외 표식 — prepare-agents 가 스스로 적는다),
#   CLAUDE_PID·CLAUDE_PROJECT_DIR(다른 세션 — 그 세션 기준의 재시작 판정이 섞인다), BASH_ENV·ENV(비대화형 bash 의 시작 파일).
# 실패해도 설치는 계속한다 — 원인을 고친 뒤 Claude Code 세션을 시작하기 전에 같은 명령을 직접 실행하면 된다.
prepare_agents_cmd="cd $TARGET_ROOT && bash .claude/skills/feature/scripts/native-agent-bridge.sh prepare-agents"
prepare_agents_ok=1
prepare_agents_out="$(cd "$TARGET_ROOT" && env -u FEATURE_PROJECT_ROOT -u FEATURE_ORIGIN_ROOT -u FEATURE_NATIVE_AGENTS_DIR -u FEATURE_CONFIG_QUERY_ONLY_PID \
  -u CLAUDE_PID -u CLAUDE_PROJECT_DIR -u BASH_ENV -u ENV bash "$TARGET_SKILL_DIR/scripts/native-agent-bridge.sh" prepare-agents 2>&1)" || prepare_agents_ok=0
# prepare-agents 가 config.sh 를 읽은 뒤 적는 한 줄(빈 값 = 미설정 → native). 이 줄이 없으면 config.sh 를 읽기 전에 실패한 것이다 — 값을 추측하지 않는다.
effective_claude_backend_line="$(printf '%s\n' "$prepare_agents_out" | sed -n 's/^\[native-agents\] effective CLAUDE_BACKEND=/=/p')"
prepare_agents_relay="$(printf '%s\n' "$prepare_agents_out" | grep -v -e '^\[native\] ' -e '^\[native-agents\] effective ' || true)"
if [ "$prepare_agents_ok" = 1 ]; then
  echo "[OK] native Agent 정의 대조(config.sh 를 로더로 읽은 값 기준): $TARGET_ROOT/.claude/agents/"
  printf '%s\n' "$prepare_agents_relay" | sed 's/^/     /'
else
  echo "[WARN] native Agent 정의를 대조하지 못했습니다(config.sh 읽기·역할별 backend 판정 포함) — 아래 원인을 고친 뒤, 이 프로젝트에서 Claude Code 세션을 시작하기 전에 실행하세요: $prepare_agents_cmd"
  printf '%s\n' "$prepare_agents_relay" | sed 's/^/       /'
  manual_steps=1
fi
if [ "$effective_claude_backend_line" = "=" ]; then
  echo "[INFO] $TARGET_SKILL_DIR/config.sh 를 읽은 결과 CLAUDE_BACKEND 가 설정되지 않았습니다 — 기본값 native 로 claude 모델을 이 세션의 native Agent 로 실행합니다. 'claude -p' 가 필요하면 CLAUDE_BACKEND=\"legacy_cli\" 를 명시하세요(claude -p 로 시작한 진행 중 피처는 SESSION_CLI_MISMATCH 로 멈춥니다)."
fi
# Codex 모델의 실행 backend: config.sh 문자열을 파싱하지 않고 prepare-agents 가 로더로 읽은 실제 값(따옴표·export·환경 변수 표현식 평가 결과)으로 판정한다.
# 빈 값 = 미설정 → app_server(legacy_exec 는 명시했을 때만). 진행 중인 피처의 세션은 backend 를 바꿔도 옮겨 가지 않고 SESSION_BACKEND_MISMATCH 로 멈춘다.
# 판정 줄이 없으면 config.sh 를 읽기 전에 실패한 것이다 — 위 [WARN] 으로 이미 알렸고, 값을 추측하지 않는다.
effective_codex_backend_line="$(printf '%s\n' "$prepare_agents_out" | sed -n 's/^\[native-agents\] effective CODEX_BACKEND=/=/p')"
effective_codex_node_line="$(printf '%s\n' "$prepare_agents_out" | sed -n 's/^\[native-agents\] effective CODEX_APP_SERVER_NODE_BIN=/=/p')"
# Node 존재 여부는 config.sh 를 평가한 prepare-agents 프로세스가 그 PATH·프로젝트 루트 기준으로 확인한 결과(1/0)만 받는다 — 설치기의 PATH 로 다시 찾지 않는다.
effective_codex_node_found="$(printf '%s\n' "$prepare_agents_out" | sed -n 's/^\[native-agents\] effective CODEX_APP_SERVER_NODE_FOUND=//p')"
effective_codex_node_major="$(printf '%s\n' "$prepare_agents_out" | sed -n 's/^\[native-agents\] effective CODEX_APP_SERVER_NODE_MAJOR=//p')"
if [ -n "$effective_codex_backend_line" ]; then
  effective_codex_backend="${effective_codex_backend_line#=}"
  if [ -z "$effective_codex_backend" ]; then
    echo "[INFO] $TARGET_SKILL_DIR/config.sh 를 읽은 결과 CODEX_BACKEND 가 설정되지 않았습니다 — 기본값 app_server 로 codex 모델을 'codex app-server' 로 실행합니다. 'codex exec' 가 필요하면 CODEX_BACKEND=\"legacy_exec\" 를 명시하세요(codex exec 로 시작한 진행 중 피처는 SESSION_BACKEND_MISMATCH 로 멈춥니다)."
    echo "       'bash $TARGET_SKILL_DIR/scripts/codex-app-server.sh preflight' 로 설치된 codex·Node.js(18+)의 호환성을 확인하세요(모델 호출 0회)."
    effective_codex_backend=app_server
  fi
  case "$effective_codex_backend" in
    app_server)
      effective_codex_node="${effective_codex_node_line#=}"
      [ -n "$effective_codex_node" ] || effective_codex_node=node
      [ "$effective_codex_node_found" = 1 ] \
        || echo "[WARN] CODEX_BACKEND=app_server 인데 Node.js 실행 파일 '$effective_codex_node'(CODEX_APP_SERVER_NODE_BIN, 비면 node)를 찾을 수 없습니다 — Codex 역할 호출이 실행 전에 멈추고(codex exec 로 대체하지 않음), 러너도 시작 때 NODE_UNAVAILABLE 로 멈춥니다(피처 계약 명령에 Node.js 18+ 필요). Node.js 18+ 를 설치하거나 config.sh 의 CODEX_APP_SERVER_NODE_BIN 을 고치세요." ;;
    legacy_exec) ;;
    *) echo "[WARN] config.sh 를 읽은 결과 CODEX_BACKEND='$effective_codex_backend' — app_server 또는 legacy_exec 만 허용합니다. Codex 역할 호출이 실행 전에 멈춥니다."; manual_steps=1 ;;
  esac
  # 피처 계약 명령(scripts/feature-contract.mjs)은 backend 와 무관하게 Node.js 18+ 가 필요하다 — 없으면 러너가 시작 때(G0) NODE_UNAVAILABLE 로 멈춘다
  if [ "$effective_codex_backend" != app_server ] && [ "$effective_codex_node_found" != 1 ]; then
    effective_codex_node="${effective_codex_node_line#=}"
    echo "[WARN] Node.js 실행 파일 '${effective_codex_node:-node}'(CODEX_APP_SERVER_NODE_BIN, 비면 node)를 찾을 수 없습니다 — 피처 계약 명령에 Node.js 18+ 가 필요해 러너가 시작 때 NODE_UNAVAILABLE 로 멈춥니다. Node.js 18+ 를 설치하거나 config.sh 의 CODEX_APP_SERVER_NODE_BIN 을 고치세요."
  fi
  # 찾았어도 18 미만이거나 버전을 읽지 못하면 같다 — backend 와 무관하게 경고한다
  if [ "$effective_codex_node_found" = 1 ]; then
    case "$effective_codex_node_major" in
      ''|*[!0-9]*) low_node=1;;
      *) if [ "$effective_codex_node_major" -ge 18 ]; then low_node=0; else low_node=1; fi;;
    esac
    effective_codex_node="${effective_codex_node_line#=}"
    [ "$low_node" = 0 ] \
      || echo "[WARN] Node.js 실행 파일 '${effective_codex_node:-node}'(CODEX_APP_SERVER_NODE_BIN, 비면 node)의 major 버전이 18 이상이 아닙니다(읽은 값: '${effective_codex_node_major:-없음}') — 피처 계약 명령에 Node.js 18+ 가 필요해 러너가 시작 때 NODE_UNAVAILABLE 로 멈춥니다. Node.js 18+ 를 설치하거나 config.sh 의 CODEX_APP_SERVER_NODE_BIN 을 고치세요."
  fi
fi

# ---------- 4. Codex 훅 ----------
TARGET_CODEX_DIR="$TARGET_ROOT/.codex"
mkdir -p "$TARGET_CODEX_DIR/hooks"
install_user_editable "$SOURCE_ROOT/.codex/hooks/worker_guard.sh" "$TARGET_CODEX_DIR/hooks/worker_guard.sh"
if [ ! -f "$TARGET_CODEX_DIR/hooks.json" ]; then
  cp "$SOURCE_ROOT/.codex/hooks.json" "$TARGET_CODEX_DIR/hooks.json"
  echo "[OK] 생성: $TARGET_CODEX_DIR/hooks.json"
elif expected_codex_command="$(jq -r '.hooks.PreToolUse[].hooks[] | select(.type == "command") | .command' "$SOURCE_ROOT/.codex/hooks.json")" \
  && ! jq -e --arg cmd "$expected_codex_command" \
    '[.hooks.PreToolUse[]?.hooks[]? | select(.type == "command" and .command == $cmd)] | length > 0' \
    "$TARGET_CODEX_DIR/hooks.json" >/dev/null; then
  echo "[WARN] $TARGET_CODEX_DIR/hooks.json 에 worker_guard.sh 항목 없음. 아래를 직접 추가하세요:"
  cat "$SOURCE_ROOT/.codex/hooks.json"
  manual_steps=1
fi

# ---------- 5. feature-live + .gitignore ----------
cp "$SOURCE_ROOT/feature-live" "$TARGET_ROOT/feature-live"
chmod +x "$TARGET_ROOT/feature-live"
echo "[OK] 갱신: $TARGET_ROOT/feature-live"

if ! grep -qE '^\.agent-work(/|/\*)?$' "$TARGET_ROOT/.gitignore" 2>/dev/null; then
  if [ -s "$TARGET_ROOT/.gitignore" ] && [ "$(tail -c 1 "$TARGET_ROOT/.gitignore" | wc -l | tr -d ' ')" -eq 0 ]; then
    printf '\n' >> "$TARGET_ROOT/.gitignore"
  fi
  printf '.agent-work/\n' >> "$TARGET_ROOT/.gitignore"
  echo "[OK] .gitignore 에 .agent-work/ 추가"
fi

# ---------- 마무리 안내 ----------
echo ""
if grep -q 'CHANGE_ME' "$TARGET_SKILL_DIR/config.sh"; then
  echo "[다음 단계] $TARGET_SKILL_DIR/config.sh 의 CHANGE_ME(TEST_CMD/LINT_CMD)를 채우세요."
  echo "            안 채우면 config.sh 가드가 모든 스크립트 실행을 거부합니다."
fi
if [ "$manual_steps" -eq 1 ]; then
  echo "[완료 — 수동 병합 필요] 위 [WARN] 항목을 처리해야 파이프라인이 온전히 동작합니다."
else
  echo "[완료] 설치/업데이트 끝."
fi
