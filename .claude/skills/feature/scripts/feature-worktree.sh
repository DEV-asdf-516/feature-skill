#!/usr/bin/env bash
# =============================================================
# 피처 전용 git worktree 부트스트랩 — feature-run.sh 가 source 하는 라이브러리 (단독 실행 아님)
# 파일 경로: .claude/skills/feature/scripts/feature-worktree.sh
# 전제: 로더(scripts/lib/bootstrap.sh)가 먼저 source 돼 있어야 한다 (WORK_DIR, snapshot_worktree_tree, compute_worktree_fingerprint).
#
# 목적: 같은 프로젝트의 여러 피처를 동시에 돌려도 상태 파일·리뷰·문서·소스 변경이 섞이지 않게,
#       피처 시작 시 전용 worktree 를 먼저 확정하고 이후 모든 단계를 그 안에서만 돈다.
#
# 결정론적 이름 (--feature <id>):
#   branch   : ${FEATURE_BRANCH_PREFIX}<id>            기본 feature/<id>
#   worktree : <main root 의 부모>/<repo 이름>-feature-<id>   (FEATURE_WORKTREE_PARENT 로 부모 디렉터리 변경 가능)
#   같은 id 로 다시 실행하면 같은 경로를 찾아 그 안의 .agent-work 를 이어서 쓴다 — 중복 생성 없음.
#
# dirty working tree 지원 (bootstrap 용 커밋 없음):
#   fingerprint(원본) → snapshot_worktree_tree(원본, tree object) → fingerprint(원본) 재확인(다르면 worktree 를 만들기 전에 실패)
#   → git worktree add --no-checkout -b <branch> <path> HEAD
#   → 임시 index 로 read-tree <snapshot> + checkout-index -a  (tracked 수정·삭제·untracked 파일이 그대로 materialize)
#   → worktree 자체 index 는 read-tree HEAD (원본의 미커밋 변경이 unstaged 로 보인다)
#   → 새 worktree 에서 다시 snapshot_worktree_tree 해 같은 tree SHA 인지 자체 검증
#   원본의 branch/HEAD/index/working tree 는 읽기만 한다. stash/reset/checkout/restore 없음. .agent-work 는 snapshot 에 없다(기존 정책).
#   gitignore 된 파일은 snapshot_worktree_tree 정책 그대로 복사하지 않는다 — 단 안전 게이트 설정(.codex, .claude/settings.json,
#   .claude/hooks)은 worktree 에 없으면 원본에서 복사한다(훅이 worktree 에서도 워커·수정자에게 적용되도록).
#
# 거부 조건: 원본 .agent-work 에서 러너가 실행 중(.runner.lock/pid 생존) / dirty submodule / HEAD 없음 / 경로가 worktree 가 아니거나 브랜치 불일치
#            / 브랜치 이름이 git ref 규칙 위반 / 안전 게이트 설정 복사 실패(fail-closed).
# 같은 트리에 두 러너가 들어오는 것을 실제로 막는 것은 feature-run.sh 의 원자적 락(mkdir .agent-work/.runner.lock)이다 — 여기의 pid 검사는 조기 안내.
# 완료 후 merge·commit·rebase·worktree 삭제는 하지 않는다. 자체 검증에 실패한 '방금 만든' worktree 만 되돌린다(사용된 적 없음).
# 유일한 예외는 사용자 승인 뒤 명시적으로 호출되는 finalize(아래 "finalize" 절, feature-run.sh --feature <id> --finalize) 다.
#
# finalize (DONE 이후, 사용자 승인 뒤에만):
#   B = feature.json.bootstrap_tree (worktree 생성 시점의 tree)   F = 지금 worktree 의 snapshot   O = 지금 원본의 snapshot
#   locate(기존 worktree 만, 없으면 만들지 않음) → validate(같은 저장소·브랜치 일치·러너 없음·DONE·승인 지문·B/F/O 읽기 가능·dirty submodule 없음)
#   → merge-tree --write-tree --merge-base=B O F 로 3-way 결과 R 을 object 로만 계산(원본 index·working tree 미접촉)
#   → archive(<원본>/.agent-work/archive/worktree/<id>/<timestamp>/ : manifest.json, feature.patch(B→F, --binary), finalize.json, agent-work/)
#   → 충돌이면 FINALIZE_CONFLICT 로 중단(원본·worktree·브랜치·archive 전부 보존, 자동 해결 없음)
#   → 원본이 validate 이후 그대로인지 재확인 → 임시 index 로 read-tree O 후 read-tree -m -u O R (실제 index 미접촉, commit/stash/checkout/reset 없음)
#   → R 이 F 와 다르면(원본의 다른 변경과 합쳐짐) R 을 임시 detached worktree 에 풀어 정상 verify 명령으로 모델 없이 검사(실패 = 반영 안 함, 검사 불가 = --accept-merge 결정 뒤에만)
#   → 원본을 다시 snapshot 해 R 과 같은지 검증(다르면 APPLY_INCOMPLETE, 자동 원복 없음 — archive 의 patch/tree 로 사람이 복구)
#   반영 원장: PENDING(archive) → APPLYING(원본 쓰기 직전) → APPLIED / APPLIED_UNAPPROVED → FINALIZED. APPLYING·APPLY_INCOMPLETE 기록의 재실행은
#   지금 원본을 기록의 O·R 과 경로 단위로 대조해 반영 완료(기록만 잇기)·미반영(새로)·일부 반영(남은 경로만)·외부 변경(멈춤)으로 나눈다.
#   → 그 뒤에만 git worktree remove + git branch -D(브랜치 = 피처 브랜치, 다른 worktree 미사용 확인). 정리 실패는 APPLIED_CLEANUP_INCOMPLETE 로 기록하고 반영은 되돌리지 않는다.
#   재실행: 같은 lifecycle(feature.json.created_at)의 FINALIZED 기록이 있으면 delta 를 다시 적용하지 않는다(already finalized / 정리만 재시도).
#   B 를 모르는 오래된 metadata 는 추측하지 않고 거부한다.
# =============================================================

FEATURE_BRANCH_PREFIX="${FEATURE_BRANCH_PREFIX:-feature/}"
FEATURE_WORKTREE_PARENT="${FEATURE_WORKTREE_PARENT:-}"
FEATURE_BOOTSTRAP_VERSION=2      # 2: bootstrap_tree(finalize 기준선 B) 추가. version 1 은 mode new 의 snapshot_tree 만 B 로 인정한다(materialize 자체 검증으로 같은 tree 가 보장된 값)
FEATURE_FINALIZE_VERSION=2      # 2: APPLYING·APPLY_INCOMPLETE 상태, merge_verification(병합 결과 M 검사 증거)

feature_id_valid() { printf '%s' "$1" | grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]*$'; }
feature_branch_valid() { git check-ref-format --branch "$1" >/dev/null 2>&1; }   # a..b, foo.lock, 끝의 . 같은 ref 부적합 이름 거부

# cwd 가 속한 저장소의 main working tree (linked worktree 안에서 실행해도 같은 값)
feature_main_root() {
  local common; common="$(git rev-parse --git-common-dir)" || return 1
  (cd "$common/.." && pwd -P)
}
feature_branch_name() { printf '%s%s' "$FEATURE_BRANCH_PREFIX" "$1"; }
feature_worktree_path() { # id main-root
  local parent="$FEATURE_WORKTREE_PARENT"
  if [ -z "$parent" ]; then parent="$(dirname "$2")"
  else case "$parent" in /*) ;; *) parent="$2/$parent";; esac; fi
  printf '%s/%s-feature-%s' "$parent" "$(basename "$2")" "$1"
}

# 그 root 의 .agent-work 에서 러너(또는 그 자식 워커·수정자)가 살아 있는가 — 러너가 mkdir 로 원자적으로 잡는 .runner.lock 의 pid.
# 이 검사는 조기 안내용이고, 같은 트리에 두 러너가 들어오는 것을 실제로 막는 것은 feature-run.sh 의 claim_runner_lock 이다.
runner_active_in() { # root
  local pid_file="$1/$WORK_DIR/.runner.lock/pid" pid
  [ -f "$pid_file" ] || return 1
  IFS= read -r pid < "$pid_file"
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  [ "$pid" != "$$" ] && kill -0 "$pid" 2>/dev/null
}
# dirty submodule 목록 (cwd 기준). 출력이 있으면 부트스트랩을 거부한다 — v1 은 submodule 의 미커밋 상태를 복제하지 않는다.
dirty_submodules() {
  [ -f .gitmodules ] || return 0
  git submodule status --recursive 2>/dev/null | grep -E '^[+U]' || true
  git submodule foreach --quiet --recursive 'git status --porcelain --untracked-files=all | sed "s|^|$sm_path: |"' 2>/dev/null || true
}

# snapshot tree 를 새 worktree 의 working tree 에 materialize 하고 자체 검증한다. 실패 시 1 (호출자가 되돌린다).
feature_worktree_materialize() { # worktree-path tree
  local wt="$1" tree="$2" gitdir idx check mode type sha path
  gitdir="$(git -C "$wt" rev-parse --absolute-git-dir)" || return 1
  idx="$gitdir/feature-bootstrap.index"
  rm -f "$idx"
  GIT_INDEX_FILE="$idx" git -C "$wt" read-tree "$tree" || return 1
  (cd "$wt" && GIT_INDEX_FILE="$idx" git checkout-index -a -f) || return 1
  rm -f "$idx"
  # gitlink(submodule) 경로는 checkout-index 가 만들지 않는다 — 빈 디렉터리를 두어 '초기화되지 않은 submodule' 상태로 유지
  while read -r mode type sha path; do
    [ "$type" = commit ] && mkdir -p "$wt/$path"
  done < <(git -C "$wt" ls-tree -r "$tree")
  # worktree 자체 index = HEAD → 원본의 미커밋 변경이 unstaged 수정·삭제·untracked 로 보인다 (원본 index 는 건드리지 않는다)
  git -C "$wt" read-tree HEAD || return 1
  git -C "$wt" update-index -q --refresh >/dev/null 2>&1 || true
  mkdir -p "$wt/$WORK_DIR"
  check="$(cd "$wt" && snapshot_worktree_tree)" || return 1
  [ "$check" = "$tree" ] || { echo "[FAIL] materialize 자체 검증 실패 — 기대 tree $tree / 실제 $check" >&2; return 1; }
}

# 안전 게이트 설정이 gitignore 돼 snapshot 에 빠졌으면 원본에서 복사 (있으면 그대로 둔다). 복사 실패는 fail-closed — 게이트 없이 진행하지 않는다.
FEATURE_GATE_ITEMS=".codex .claude/settings.json .claude/hooks"
# 원본에는 있는데 worktree 에 없는 안전 게이트 설정을 한 줄에 하나씩 출력한다(읽기 전용 — 복사하지 않는다).
feature_worktree_missing_gates() { # source-root worktree-path
  local item
  for item in $FEATURE_GATE_ITEMS; do
    [ -e "$1/$item" ] && [ ! -e "$2/$item" ] && printf '%s\n' "$item"
  done
  return 0
}
feature_worktree_copy_gates() { # source-root worktree-path
  local src="$1" wt="$2" item
  for item in $(feature_worktree_missing_gates "$src" "$wt"); do
    mkdir -p "$(dirname "$wt/$item")" && cp -R "$src/$item" "$wt/$item" \
      || { echo "[FAIL] 안전 게이트 설정 복사 실패: $item → $wt — 훅 없이 worktree 를 쓰지 않는다" >&2; return 1; }
    echo "[feature-run] 안전 게이트 설정 복사(gitignore 됨): $item → $wt"
  done
  [ -e "$wt/.codex" ] || echo "[WARN] $wt/.codex 없음 — codex 훅(worker_guard)이 이 worktree 에 적용되지 않는다." >&2
  return 0
}

# 원본에만 있는 gitignore 대상(의존성 폴더·가상환경·테스트 입력·로컬 설정)을 유료 호출 전에 알린다 — 복사하지 않는다(비밀 파일을 옮기지 않는다).
# 빠진 입력은 테스트·검사가 명령을 못 찾거나(exit 126·127 → INCONCLUSIVE) 실패하게 만든다. 무엇을 옮길지는 사용자·프로젝트가 정한다.
feature_worktree_ignored_report() { # source-root worktree-path
  local src="$1" wt="$2" entry missing=() n
  while IFS= read -r entry; do
    case "$entry" in "$WORK_DIR"|"$WORK_DIR"/*|.claude|.claude/*|.codex|.codex/*|.git|.git/*) continue;; esac
    [ -e "$wt/${entry%/}" ] || missing+=("$entry")
  done < <(git -C "$src" ls-files --others --ignored --exclude-standard --directory 2>/dev/null)
  n=${#missing[@]}
  [ "$n" -gt 0 ] || return 0
  echo "[WARN] 원본에는 있지만 피처 worktree 에는 없는 gitignore 대상 ${n}개(복사하지 않았다 — 테스트·검사가 필요로 하면 워커 전에 설치·복사한다):" >&2
  printf '  %s\n' "${missing[@]:0:20}" >&2
  [ "$n" -le 20 ] || echo "  … 외 $((n - 20))개" >&2
  return 0
}

# 이미 있는 경로가 이 저장소의 피처 worktree(루트·같은 common dir·main 아님·브랜치 일치)인지 본다. 읽기만 한다 — 아무것도 만들거나 복사하지 않는다.
feature_worktree_check_existing() { # path branch main-root
  local path="$1" branch="$2" main_root="$3" wt_root wt_common main_common wt_branch
  wt_root="$(git -C "$path" rev-parse --show-toplevel 2>/dev/null)" || { echo "[FAIL] $path 가 있지만 git worktree 가 아님 — 다른 경로를 --worktree 로 지정하거나 정리 후 재실행" >&2; return 1; }
  [ "$(cd "$wt_root" && pwd -P)" = "$(cd "$path" && pwd -P)" ] || { echo "[FAIL] $path 는 worktree 루트가 아님 ($wt_root 의 하위)" >&2; return 1; }
  wt_common="$(cd "$path" && cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  main_common="$(cd "$main_root" && cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  [ "$wt_common" = "$main_common" ] || { echo "[FAIL] $path 는 이 저장소의 worktree 가 아님 (common dir $wt_common)" >&2; return 1; }
  [ "$(cd "$path" && pwd -P)" != "$(cd "$main_root" && pwd -P)" ] || { echo "[FAIL] 피처 worktree 경로가 main working tree 와 같음" >&2; return 1; }
  wt_branch="$(git -C "$path" symbolic-ref --short -q HEAD || true)"
  [ "$wt_branch" = "$branch" ] || { echo "[FAIL] $path 의 브랜치($wt_branch)가 피처 브랜치($branch)와 다름 — 다른 피처의 worktree 이거나 수동 변경. 정리 후 재실행" >&2; return 1; }
}
# 읽기 전용 미리 보기(--contract-impact)용: 기존 피처 worktree 를 찾아 검증만 한다. 부트스트랩과 달리 worktree·브랜치·feature.json 을 만들지 않고
# 안전 게이트 설정도 복사하지 않는다(누락은 feature_worktree_missing_gates 로 보고만 한다). 결과: FEATURE_ROOT FEATURE_BRANCH FEATURE_WORKTREE_MODE=preview
feature_worktree_locate_readonly() { # id [branch-override] [path-override]
  local id="$1" branch="${2:-}" path="${3:-}" main_root
  feature_id_valid "$id" || { echo "[FAIL] --feature 식별자는 영숫자로 시작하고 [A-Za-z0-9._-] 만 허용: '$id'" >&2; return 1; }
  main_root="$(feature_main_root)" || return 1
  [ -n "$branch" ] || branch="$(feature_branch_name "$id")"
  [ -n "$path" ] || path="$(feature_worktree_path "$id" "$main_root")"
  case "$path" in /*) ;; *) path="$(pwd)/$path";; esac
  [ -d "$path" ] || { echo "[FAIL] 피처 worktree 가 없다($path) — 미리 보기는 worktree 를 만들지 않는다. 진행 중인 피처에만 쓴다" >&2; return 1; }
  feature_worktree_check_existing "$path" "$branch" "$main_root" || return 1
  FEATURE_BRANCH="$branch"; FEATURE_SNAPSHOT_TREE=""; FEATURE_WORKTREE_MODE=preview
  FEATURE_ROOT="$(cd "$path" && pwd -P)"
}

# 결과: FEATURE_ROOT FEATURE_BRANCH FEATURE_WORKTREE_MODE(new|new-from-branch|reused) FEATURE_SNAPSHOT_TREE
feature_worktree_bootstrap() { # id [branch-override] [path-override]
  local id="$1" branch="${2:-}" path="${3:-}" source_root main_root fp_before fp_after tree created_branch=0 created_worktree=0
  # 이 호출이 만든 것만 되돌린다 — worktree 와 브랜치는 따로 센다(기존 브랜치로 만든 worktree 는 worktree 만 제거, 브랜치 보존)
  undo_created() {
    [ "$created_worktree" = 1 ] && { echo "[FAIL] 방금 만든(사용된 적 없는) worktree 를 되돌린다: $path" >&2; git -C "$source_root" worktree remove --force "$path" >/dev/null 2>&1 || true; }
    [ "$created_branch" = 1 ] && { echo "[FAIL] 방금 만든 브랜치를 되돌린다: $branch" >&2; git -C "$source_root" branch -D "$branch" >/dev/null 2>&1 || true; }
    return 0
  }
  feature_id_valid "$id" || { echo "[FAIL] --feature 식별자는 영숫자로 시작하고 [A-Za-z0-9._-] 만 허용: '$id'" >&2; return 1; }
  source_root="$(git rev-parse --show-toplevel)" || { echo "[FAIL] git 저장소 안에서 실행해야 한다" >&2; return 1; }
  main_root="$(feature_main_root)" || return 1
  [ -n "$branch" ] || branch="$(feature_branch_name "$id")"
  feature_branch_valid "$branch" || { echo "[FAIL] 피처 브랜치 이름이 git ref 규칙에 맞지 않음: '$branch' (--feature '$id')" >&2; return 1; }
  [ -n "$path" ] || path="$(feature_worktree_path "$id" "$main_root")"
  case "$path" in /*) ;; *) path="$(pwd)/$path";; esac
  FEATURE_BRANCH="$branch"; FEATURE_SNAPSHOT_TREE=""

  # ---------- 재실행: 기존 worktree 재사용 ----------
  if [ -e "$path" ]; then
    feature_worktree_check_existing "$path" "$branch" "$main_root" || return 1
    if runner_active_in "$path"; then
      local lock_pid holder_rid cont_dir="$path/$WORK_DIR/native-agent" cont_status_cmd
      lock_pid="$(cat "$path/$WORK_DIR/.runner.lock/pid" 2>/dev/null || true)"
      cont_status_cmd="bash $(feature_shell_word "$FEATURE_SKILL_DIR/scripts/native-continuation.sh") status --dir $(feature_shell_word "$cont_dir")"
      if holder_rid="$(bash "$FEATURE_SKILL_DIR/scripts/native-continuation.sh" status --dir "$cont_dir" --holder-pid "$lock_pid" 2>/dev/null)"; then
        echo "[FAIL] $path 에서 러너가 이미 실행 중(pid $lock_pid) — 자동 재개 요청 $holder_rid 가 진행을 소유한다. 같은 명령을 다시 실행하지 않고 [FEATURE-CONTINUATION] 알림을 기다린다. 상태 확인(읽기 전용): $cont_status_cmd" >&2
      else
        echo "[FAIL] $path 에서 러너가 이미 실행 중(pid $lock_pid) — 이 피처의 다른 러너가 돌고 있다. 같은 피처를 동시에 두 번 돌리지 않는다. 상태 확인(읽기 전용): $cont_status_cmd" >&2
      fi
      return 1
    fi
    [ -f "$path/$WORK_DIR/feature.json" ] || echo "[WARN] $path/$WORK_DIR/feature.json 없음 — 이 러너가 만든 worktree 가 아니지만 브랜치가 일치해 재사용" >&2
    feature_worktree_copy_gates "$source_root" "$path" || return 1
    feature_worktree_ignored_report "$source_root" "$path"
    FEATURE_ROOT="$(cd "$path" && pwd -P)"; FEATURE_WORKTREE_MODE=reused
    echo "[feature-run] 피처 worktree 재사용: $FEATURE_ROOT (branch $branch)"
    return 0
  fi

  # ---------- 신규 ----------
  git -C "$source_root" rev-parse --verify -q HEAD >/dev/null || { echo "[FAIL] HEAD 커밋 없음 — 피처 worktree 는 HEAD 기준으로 만든다" >&2; return 1; }
  ! runner_active_in "$source_root" \
    || { echo "[FAIL] 원본 working tree($source_root)에서 러너가 실행 중(pid $(cat "$source_root/$WORK_DIR/.runner.lock/pid")) — 그 실행이 바꾸는 트리를 snapshot 하지 않는다. 끝난 뒤 재실행" >&2; return 1; }
  local dirty; dirty="$(cd "$source_root" && dirty_submodules)"
  [ -z "$dirty" ] || { echo "[FAIL] dirty submodule 이 있어 부트스트랩 거부 (v1 은 submodule 상태를 복제하지 않는다). 먼저 정리:" >&2; printf '  %s\n' "$dirty" >&2; return 1; }
  mkdir -p "$(dirname "$path")" || return 1

  if git -C "$source_root" rev-parse --verify -q "refs/heads/$branch" >/dev/null; then
    # 브랜치는 있고 worktree 디렉터리만 없음(이전에 정리됨) — 브랜치 내용 그대로 체크아웃, snapshot 없음
    git -C "$source_root" worktree add "$path" "$branch" || { echo "[FAIL] git worktree add 실패" >&2; return 1; }
    created_worktree=1
    FEATURE_WORKTREE_MODE=new-from-branch
    echo "[feature-run] 피처 worktree 생성(기존 브랜치 $branch 체크아웃, 원본 dirty 상태는 반영하지 않음): $path"
  else
    # 원본의 현재 상태를 tree object 로 찍고, 그 사이 원본이 바뀌지 않았는지 지문으로 확인한다
    mkdir -p "$source_root/$WORK_DIR" || return 1
    fp_before="$(cd "$source_root" && compute_worktree_fingerprint)" || { echo "[FAIL] 원본 지문 계산 실패" >&2; return 1; }
    tree="$(cd "$source_root" && snapshot_worktree_tree)" || { echo "[FAIL] 원본 snapshot 실패" >&2; return 1; }
    # 테스트 전용 seam: snapshot 과 지문 재확인 사이에 원본을 바꾸는 writer 를 흉내 낸다
    [ -z "${FEATURE_BOOTSTRAP_DEBUG_HOOK:-}" ] || (cd "$source_root" && eval "$FEATURE_BOOTSTRAP_DEBUG_HOOK")
    fp_after="$(cd "$source_root" && compute_worktree_fingerprint)" || { echo "[FAIL] 원본 지문 재계산 실패" >&2; return 1; }
    [ "$fp_before" = "$fp_after" ] \
      || { echo "[FAIL] snapshot 도중 원본 working tree 가 바뀜(다른 writer) — 일관되지 않은 snapshot 이라 worktree 를 만들지 않음. 원본이 조용해진 뒤 재실행" >&2; return 1; }
    git -C "$source_root" worktree add --no-checkout -b "$branch" "$path" HEAD || { echo "[FAIL] git worktree add --no-checkout 실패" >&2; return 1; }
    created_worktree=1; created_branch=1
    feature_worktree_materialize "$path" "$tree" || { echo "[FAIL] snapshot materialize 실패" >&2; undo_created; return 1; }
    FEATURE_SNAPSHOT_TREE="$tree"; FEATURE_WORKTREE_MODE=new
    echo "[feature-run] 피처 worktree 생성: $path (branch $branch, HEAD $(git -C "$source_root" rev-parse --short HEAD), snapshot tree $tree)"
  fi

  feature_worktree_copy_gates "$source_root" "$path" || { undo_created; return 1; }
  feature_worktree_ignored_report "$source_root" "$path"
  FEATURE_ROOT="$(cd "$path" && pwd -P)"
  mkdir -p "$FEATURE_ROOT/$WORK_DIR"
  # finalize 기준선 B: 이 worktree 가 처음 가진 tree. snapshot 경로는 materialize 가 검증한 snapshot tree, 기존 브랜치 체크아웃은 지금 worktree 를 찍는다.
  local bootstrap_tree="$FEATURE_SNAPSHOT_TREE"
  if [ -z "$bootstrap_tree" ]; then
    bootstrap_tree="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || { echo "[FAIL] 새 worktree 의 bootstrap tree 기록 실패" >&2; undo_created; return 1; }
  fi
  jq -n --argjson version "$FEATURE_BOOTSTRAP_VERSION" --arg feature "$id" --arg branch "$branch" --arg worktree "$FEATURE_ROOT" \
    --arg source_root "$(cd "$source_root" && pwd -P)" --arg main_root "$main_root" --arg head "$(git -C "$source_root" rev-parse HEAD)" \
    --arg tree "$FEATURE_SNAPSHOT_TREE" --arg bootstrap_tree "$bootstrap_tree" --arg mode "$FEATURE_WORKTREE_MODE" --arg now "$(date '+%FT%T%z')" \
    '{version:$version, feature:$feature, branch:$branch, worktree:$worktree, source_root:$source_root, main_root:$main_root,
      head:$head, snapshot_tree:(if $tree=="" then null else $tree end), bootstrap_tree:$bootstrap_tree, mode:$mode, created_at:$now}' \
    > "$FEATURE_ROOT/$WORK_DIR/feature.json.tmp" && mv "$FEATURE_ROOT/$WORK_DIR/feature.json.tmp" "$FEATURE_ROOT/$WORK_DIR/feature.json"
}

# =============================================================
# finalize — DONE 이후 사용자 승인 뒤 feature-run.sh --feature <id> --finalize 가 호출한다.
# 여기의 어떤 함수도 feature_worktree_bootstrap 을 부르지 않는다(정리된 worktree 를 다시 만드는 파괴적 재실행 방지).
# 원본에 대해 commit / stash / checkout / reset / 실제 index 변경은 하지 않는다 — 결과는 working tree 변경으로만 들어간다.
# =============================================================

feature_finalize_archive_dir() { printf '%s/%s/archive/worktree/%s' "$1" "$WORK_DIR" "$2"; }   # source-root id
# 가장 최근 finalize 기록(finalize.json) 경로. 없으면 1.
feature_finalize_latest_record() { # source-root id
  local f; f="$(ls -1d "$(feature_finalize_archive_dir "$1" "$2")"/*/finalize.json 2>/dev/null | sed 's|/finalize\.json$||' | sort | tail -1)"
  [ -n "$f" ] && printf '%s/finalize.json' "$f"
}
# 원본이 될 수 있는 working tree(물리 경로, 한 줄에 하나) — main 이 먼저, 그다음 지금 있는 연결된 worktree. cwd 의 저장소 기준
feature_origin_roots() {
  local list path
  feature_main_root || return 1
  list="$(git worktree list --porcelain)" || return 1
  while IFS= read -r path; do
    [ ! -d "$path" ] || (cd "$path" && pwd -P) || return 1
  done <<< "$(sed -n 's/^worktree //p' <<< "$list" | sed 1d)"
}
feature_finalize_archives() { # origin-root id → stdout: 그 원본에 있는 그 피처의 archive 디렉터리. 최신이 먼저
  { ls -1d "$(feature_finalize_archive_dir "$1" "$2")"/*/ 2>/dev/null || true; } | sed 's|/$||' | sort -r
}
feature_finalize_record_check() { # origin-root id archive-dir → 0 쓸 수 있는 기록 / 1 stdout: 쓸 수 없는 까닭
  local rec="$3/finalize.json" fields feature_ok has_source source bound
  [ -f "$rec" ] || { echo "finalize.json 이 없다"; return 1; }
  fields="$(jq -rs --arg id "$2" 'if length == 1 and (.[0] | type) == "object" then .[0] | .feature == $id, has("source_root"), (.source_root // "") else error("not a record") end' "$rec" 2>/dev/null)" \
    || { echo "finalize.json 을 읽을 수 없다"; return 1; }
  { read -r feature_ok; read -r has_source; IFS= read -r source; } <<< "$fields"
  [ "$feature_ok" = true ] || { echo "finalize.json 의 feature 가 $2 가 아니다"; return 1; }
  [ "$has_source" = false ] || [ -n "$source" ] || { echo "finalize.json 의 source_root 가 비어 있어 원본을 가리키지 않는다"; return 1; }
  [ -z "$source" ] || [ "$(cd "$source" 2>/dev/null && pwd -P)" = "$1" ] || { echo "finalize.json 의 원본($source)이 기록이 있는 원본과 다르다"; return 1; }
  jq -e '(.base_tree | type == "string" and . != "") and (.feature_tree | type == "string" and . != "")' "$rec" >/dev/null 2>&1 \
    || { echo "finalize.json 에 base_tree 또는 feature_tree 가 없다"; return 1; }
  [ -f "$3/feature.patch" ] && [ -r "$3/feature.patch" ] && [ -s "$3/feature.patch" ] || { echo "feature.patch 가 없거나 비었다"; return 1; }
  binding_read "$3" || { echo "RUNTIME_BINDING_INVALID: 런타임 결속을 읽을 수 없거나 archive 의 사본끼리 다르다($BINDING_SOURCE)"; return 1; }
  [ -n "$BINDING_JSON" ] || return 0
  bound="$(jq -r .origin_root <<< "$BINDING_JSON")"
  [ "$(cd "$bound" 2>/dev/null && pwd -P)" = "$1" ] || { echo "RUNTIME_BINDING_INVALID: 런타임 결속의 원본($bound)이 기록이 있는 원본과 다르다"; return 1; }
}
# finalize 된 피처의 원본을 정하고 그 원본의 최신 유효 기록을 고른다 — patch 스크립트와 진입 명령의 버전 선택이 같이 쓴다.
# 지금 working tree 에 기록이 있으면 그 원본, 없으면 기록을 가진 유일한 원본. 유효한 기록이 없어도 다른 원본으로 넘어가지 않는다.
# 반환 0 stdout: finalize.json 경로 / 2 어느 원본에도 기록이 없음 / 1 원본을 정할 수 없거나 유효한 기록이 없음. 까닭은 stderr
feature_finalize_select_record() { # id
  local id="$1" top roots root origin holders="" dir cause causes=""
  top="$(git rev-parse --show-toplevel)" && top="$(cd "$top" && pwd -P)" && roots="$(feature_origin_roots)" \
    || { echo "[FAIL] feature $id 의 원본 후보(저장소의 working tree 목록)를 읽을 수 없다" >&2; return 1; }
  while IFS= read -r root; do
    [ -z "$(feature_finalize_archives "$root" "$id")" ] || holders="$holders$root"$'\n'
  done <<< "$roots"
  holders="${holders%$'\n'}"
  [ -n "$holders" ] || { echo "[INFO] feature $id 의 finalize 기록이 이 저장소의 어느 원본에도 없다" >&2; return 2; }
  origin="$holders"
  if grep -qxF -- "$top" <<< "$holders"; then origin="$top"; fi
  case "$origin" in *$'\n'*)
    echo "[FAIL] feature $id 의 finalize 기록이 여러 원본에 있어 하나로 정할 수 없다 — 아래 원본 가운데 하나에서 실행한다:" >&2
    sed 's/^/  /' <<< "$holders" >&2
    return 1 ;;
  esac
  while IFS= read -r dir; do
    if cause="$(feature_finalize_record_check "$origin" "$id" "$dir")"; then
      [ -z "$causes" ] || printf '[WARN] 더 최근의 finalize 기록을 쓸 수 없어 건너뛴다:\n%s' "$causes" >&2
      printf '%s/finalize.json\n' "$dir"
      return 0
    fi
    causes="$causes  $dir: $cause"$'\n'
  done <<< "$(feature_finalize_archives "$origin" "$id")"
  printf '[FAIL] feature %s 의 유효한 finalize 기록이 원본 %s 에 없다 — 다른 원본이나 기본 버전으로 대신하지 않는다:\n%s' "$id" "$origin" "$causes" >&2
  return 1
}
# FINALIZED 기록의 source_after_tree 와 지금 원본 tree 가 같은가 — finalize 이후 커밋 전에 오케스트레이터가 확인한다.
# (worktree 가 있는 DONE 은 verify_approved_fingerprint, worktree 를 정리한 FINALIZED 는 이 함수.) 기록이 없거나 다르면 1.
feature_finalized_source_current() { # id [source-root]
  local id="$1" src="${2:-}" rec after now
  [ -n "$src" ] || src="$(git rev-parse --show-toplevel)" || return 1
  rec="$(feature_finalize_latest_record "$src" "$id")" || { echo "[FAIL] feature $id 의 finalize 기록 없음: $(feature_finalize_archive_dir "$src" "$id")" >&2; return 1; }
  case "$(jq -r '.status' "$rec")" in
    FINALIZED) ;;
    APPLIED_UNAPPROVED) echo "[주의] 마지막 반영은 리뷰 승인 없는 사용자 수용(APPLIED_UNAPPROVED)이다 — 미해결 issue: $(jq -r '[.acceptance.unresolved_issue_ids[]?] | join(",")' "$rec")" >&2;;
    *) echo "[FAIL] 마지막 finalize 기록이 FINALIZED 가 아님($(jq -r '.status' "$rec")): $rec" >&2; return 1;;
  esac
  after="$(jq -r '.source_after_tree // empty' "$rec")"
  now="$(cd "$src" && snapshot_worktree_tree)" || return 1
  [ "$now" = "$after" ] || { echo "[FINALIZE_STALE] finalize 이후 원본 working tree 가 바뀜 (finalize 시 $after / 지금 $now) — 승인된 상태 그대로가 아니다. 변경을 확인한 뒤 결정" >&2; return 1; }
  echo "finalize 결과와 원본 일치 — finalize 이후 변경 없음 (tree $after, 기록 $rec)"
}

# 기존 worktree 를 찾기만 한다(생성 없음). 결과: FEATURE_ROOT FEATURE_BRANCH FEATURE_META FEATURE_SOURCE_ROOT FEATURE_MAIN_ROOT
# 반환 0 찾음 / 2 worktree 디렉터리 없음 / 1 있지만 이 피처의 worktree 가 아니거나 metadata 부적합
feature_worktree_locate_existing() { # id [branch-override] [path-override]
  local id="$1" branch="${2:-}" path="${3:-}" main_root wt_root wt_common main_common wt_branch
  feature_id_valid "$id" || { echo "[FAIL] --feature 식별자는 영숫자로 시작하고 [A-Za-z0-9._-] 만 허용: '$id'" >&2; return 1; }
  main_root="$(feature_main_root)" || return 1
  [ -n "$branch" ] || branch="$(feature_branch_name "$id")"
  [ -n "$path" ] || path="$(feature_worktree_path "$id" "$main_root")"
  case "$path" in /*) ;; *) path="$(pwd)/$path";; esac
  FEATURE_BRANCH="$branch"; FEATURE_MAIN_ROOT="$main_root"; FEATURE_ROOT=""; FEATURE_META=""; FEATURE_SOURCE_ROOT=""; FEATURE_WORKTREE_PATH="$path"
  [ -e "$path" ] || return 2
  wt_root="$(git -C "$path" rev-parse --show-toplevel 2>/dev/null)" || { echo "[FAIL] $path 가 있지만 git worktree 가 아님" >&2; return 1; }
  [ "$(cd "$wt_root" && pwd -P)" = "$(cd "$path" && pwd -P)" ] || { echo "[FAIL] $path 는 worktree 루트가 아님 ($wt_root 의 하위)" >&2; return 1; }
  wt_common="$(cd "$path" && cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  main_common="$(cd "$main_root" && cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  [ "$wt_common" = "$main_common" ] || { echo "[FAIL] $path 는 이 저장소의 worktree 가 아님 (common dir $wt_common)" >&2; return 1; }
  [ "$(cd "$path" && pwd -P)" != "$(cd "$main_root" && pwd -P)" ] || { echo "[FAIL] 피처 worktree 경로가 main working tree 와 같음" >&2; return 1; }
  wt_branch="$(git -C "$path" symbolic-ref --short -q HEAD || true)"
  [ "$wt_branch" = "$branch" ] || { echo "[FAIL] $path 의 브랜치($wt_branch)가 피처 브랜치($branch)와 다름 — 다른 피처의 worktree 이거나 수동 변경" >&2; return 1; }
  FEATURE_ROOT="$(cd "$path" && pwd -P)"
  FEATURE_META="$FEATURE_ROOT/$WORK_DIR/feature.json"
  [ -f "$FEATURE_META" ] && jq -e . "$FEATURE_META" >/dev/null 2>&1 \
    || { echo "[FAIL] $FEATURE_META 없음/손상 — 이 러너가 만든 worktree 가 아니라 finalize 기준선(B)을 알 수 없다. finalize 하지 않는다" >&2; return 1; }
  [ "$(jq -r '.feature // empty' "$FEATURE_META")" = "$id" ] || { echo "[FAIL] feature.json 의 feature($(jq -r .feature "$FEATURE_META"))가 --feature $id 와 다름" >&2; return 1; }
  [ "$(jq -r '.branch // empty' "$FEATURE_META")" = "$branch" ] || { echo "[FAIL] feature.json 의 branch($(jq -r .branch "$FEATURE_META"))가 $branch 와 다름" >&2; return 1; }
  FEATURE_SOURCE_ROOT="$(jq -r '.source_root // empty' "$FEATURE_META")"
  [ -n "$FEATURE_SOURCE_ROOT" ] || { echo "[FAIL] feature.json 에 source_root 없음 — 반영 대상 working tree 를 알 수 없다" >&2; return 1; }
  return 0
}

# finalize 전 검증. 원본·worktree 를 바꾸지 않는다. 결과: FINALIZE_BASE_TREE(B) FINALIZE_FEATURE_TREE(F) FINALIZE_SOURCE_TREE(O)
feature_worktree_validate_finalize() {
  local src="$FEATURE_SOURCE_ROOT" wt="$FEATURE_ROOT" src_common wt_common dirty status ua_why
  [ -d "$src" ] || { echo "[FAIL] 원본 working tree 없음: $src" >&2; return 1; }
  src_common="$(cd "$src" && cd "$(git rev-parse --git-common-dir 2>/dev/null)" && pwd -P)" || { echo "[FAIL] 원본 $src 가 git working tree 가 아님" >&2; return 1; }
  wt_common="$(cd "$wt" && cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  [ "$src_common" = "$wt_common" ] || { echo "[FAIL] 원본($src)과 피처 worktree($wt)가 같은 저장소가 아님" >&2; return 1; }
  [ "$(cd "$(git -C "$src" rev-parse --show-toplevel)" && pwd -P)" = "$(cd "$src" && pwd -P)" ] || { echo "[FAIL] $src 가 working tree 루트가 아님" >&2; return 1; }
  [ "$(cd "$(git rev-parse --show-toplevel)" && pwd -P)" = "$(cd "$src" && pwd -P)" ] \
    || { echo "[FAIL] --finalize 는 피처를 시작한 원본 working tree($src)에서 실행해야 한다 (지금: $(git rev-parse --show-toplevel))" >&2; return 1; }
  git -C "$src" worktree list --porcelain | grep -qx "worktree $wt" || { echo "[FAIL] $wt 가 git worktree list 에 등록되지 않음" >&2; return 1; }
  ! runner_active_in "$wt" || { echo "[FAIL] 피처 worktree 에서 러너가 실행 중(pid $(cat "$wt/$WORK_DIR/.runner.lock/pid")) — 끝난 뒤 finalize" >&2; return 1; }
  ! runner_active_in "$src" || { echo "[FAIL] 원본 working tree 에서 러너가 실행 중(pid $(cat "$src/$WORK_DIR/.runner.lock/pid")) — 그 실행이 바꾸는 트리에 반영하지 않는다" >&2; return 1; }
  [ -f "$wt/$WORK_DIR/run-state.json" ] || { echo "[FAIL] $wt/$WORK_DIR/run-state.json 없음 — DONE 이 아니면 finalize 하지 않는다" >&2; return 1; }
  status="$(jq -r '.status // empty' "$wt/$WORK_DIR/run-state.json")"
  if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
    # 리뷰 승인 대신 사용자 수용 기록을 본다 — approved.fingerprint 는 보지도 쓰지도 않는다(이전 APPROVE 의 낡은 지문이 남아 있을 수 있다)
    [ "$status" = USER_ACCEPTED_UNAPPROVED ] \
      || { echo "[FAIL] run-state 가 USER_ACCEPTED_UNAPPROVED 가 아님(status ${status:-없음}) — 미승인 반영은 리뷰 에스컬레이션에 ACCEPT_CURRENT 로 답하고 최종 검사를 통과한 피처에만. 정상 DONE 이면 --finalize" >&2; return 1; }
    ua_why="$(cd "$wt" && user_acceptance_current)" \
      || { echo "[FAIL] 사용자 수용 기록이 지금 worktree 와 맞지 않음: $ua_why — 수용·검사한 코드가 아니면 반영하지 않는다(새 수용이 필요)" >&2; return 1; }
    # 처리 중인 native 요청(발행·전송·결과 대기)이 남아 있으면 그 결과가 worktree 를 바꿀 수 있다 — 반영하지 않는다
    if [ -f "$wt/$WORK_DIR/native-agent/pending.json" ]; then
      ua_why="$(jq -r '.request_path // empty' "$wt/$WORK_DIR/native-agent/pending.json" 2>/dev/null)"
      case "$( [ -n "$ua_why" ] && [ -f "$ua_why" ] && jq -r '.state // empty' "$ua_why" 2>/dev/null)" in
        PREPARED|DISPATCHING|DISPATCHED|RESULT_READY)
          echo "[FAIL] 피처 worktree 에 처리 중인 native 요청이 있다($ua_why, state $(jq -r .state "$ua_why")) — 그 Agent 결과가 worktree 를 바꿀 수 있으므로 반영하지 않는다. 요청을 끝내거나 사용자 확인 뒤 정리한 다음 다시 --plan" >&2; return 1;;
      esac
    fi
  else
    if [ "$status" = USER_ACCEPTED_UNAPPROVED ]; then
      echo "[FAIL] 이 피처는 리뷰 승인 없이 사용자 수용으로 끝났다(USER_ACCEPTED_UNAPPROVED) — 정상 finalize(DONE)가 아니다. 반영하려면 feature-run.sh --feature $(jq -r .feature "$FEATURE_META") --apply-unapproved --plan" >&2; return 1
    fi
    [ "$status" = DONE ] || { echo "[FAIL] run-state 가 DONE 이 아님(status ${status:-없음}, stage $(jq -r '.stage' "$wt/$WORK_DIR/run-state.json")) — finalize 는 DONE 이후에만" >&2; return 1; }
    (cd "$wt" && verify_approved_fingerprint >/dev/null) \
      || { echo "[FAIL] 승인 지문이 유효하지 않음 — DONE 이후 worktree 가 바뀌었다. 사용자 승인 뒤 feature-run.sh --feature $(jq -r .feature "$FEATURE_META") --reapprove 로 재리뷰·verify(유료 리뷰어 호출)를 거친 뒤 finalize" >&2; return 1; }
  fi
  FINALIZE_BASE_TREE="$(jq -r 'if (.bootstrap_tree // "") != "" then .bootstrap_tree elif .mode == "new" and (.snapshot_tree // "") != "" then .snapshot_tree else "" end' "$FEATURE_META")"
  [ -n "$FINALIZE_BASE_TREE" ] \
    || { echo "[FAIL] feature.json(version $(jq -r .version "$FEATURE_META"), mode $(jq -r .mode "$FEATURE_META"))에 finalize 기준선(bootstrap_tree)이 없다 — 이 worktree 가 처음 가진 tree 를 추측하지 않는다. 결과는 사람이 직접 옮긴다(worktree·브랜치 유지)" >&2; return 1; }
  git -C "$src" cat-file -e "$FINALIZE_BASE_TREE^{tree}" 2>/dev/null || { echo "[FAIL] 기준선 tree 를 읽을 수 없음: $FINALIZE_BASE_TREE (gc 등으로 유실)" >&2; return 1; }
  dirty="$(cd "$src" && dirty_submodules)"
  [ -z "$dirty" ] || { echo "[FAIL] 원본에 dirty submodule 이 있어 finalize 거부 (snapshot 정책이 submodule 상태를 표현하지 않는다):" >&2; printf '  %s\n' "$dirty" >&2; return 1; }
  dirty="$(cd "$wt" && dirty_submodules)"
  [ -z "$dirty" ] || { echo "[FAIL] 피처 worktree 에 dirty submodule 이 있어 finalize 거부:" >&2; printf '  %s\n' "$dirty" >&2; return 1; }
  FINALIZE_FEATURE_TREE="$(cd "$wt" && snapshot_worktree_tree)" || { echo "[FAIL] 피처 worktree snapshot 실패" >&2; return 1; }
  if [ "${FINALIZE_MODE:-approved}" = unapproved ] && [ "$FINALIZE_FEATURE_TREE" != "$(jq -r '.tree' "$wt/$USER_ACCEPTANCE")" ]; then
    echo "[FAIL] 반영할 피처 tree(${FINALIZE_FEATURE_TREE:0:12})가 수용·검사한 tree($(jq -r '.tree' "$wt/$USER_ACCEPTANCE" | cut -c1-12))와 다르다 — 검사 뒤 worktree 가 바뀌었다. 반영하지 않는다" >&2; return 1
  fi
  mkdir -p "$src/$WORK_DIR" || return 1
  FINALIZE_SOURCE_TREE="$(cd "$src" && snapshot_worktree_tree)" || { echo "[FAIL] 원본 snapshot 실패" >&2; return 1; }
  return 0
}

# B/O/F 3-way 결과를 object 로만 계산한다(원본 index·working tree 미접촉). 0: FINALIZE_MERGE_TREE / 2: 충돌(FINALIZE_CONFLICT_FILES, 줄 단위) / 1: 오류
feature_finalize_compute_merge() {
  local out rc=0
  FINALIZE_MERGE_TREE=""; FINALIZE_CONFLICT_FILES=""
  out="$(git -C "$FEATURE_SOURCE_ROOT" merge-tree --write-tree --name-only -z --merge-base="$FINALIZE_BASE_TREE" "$FINALIZE_SOURCE_TREE" "$FINALIZE_FEATURE_TREE" | tr '\0' '\n'; exit "${PIPESTATUS[0]}")" || rc=$?
  case "$rc" in
    0) FINALIZE_MERGE_TREE="$out"; return 0;;
    1) FINALIZE_MERGE_TREE="$(printf '%s\n' "$out" | head -1)"
       FINALIZE_CONFLICT_FILES="$(printf '%s\n' "$out" | awk 'NR==1{next} /^$/{exit} {print}')"
       return 2;;
    *) echo "[FAIL] git merge-tree 실패 (exit $rc) — git 2.38 이상이 필요하다" >&2; return 1;;
  esac
}

# 충돌 경로마다 사용자가 고른 쪽(feature = F, source = O)의 내용으로 결과 tree 를 object 로만 만든다(임시 index — 원본·실제 index 미접촉).
# 충돌 경로 전부를 정확히 한 번씩 지정해야 한다. 결과: FINALIZE_MERGE_TREE(해결 결과) FINALIZE_CONFLICT_RESOLUTIONS(JSON) / 실패 1
feature_finalize_resolve_conflicts() {
  local spec path side idx gitdir entry tree listed="" missing="" bad="" res='[]'
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    path="${spec%=*}"; side="${spec##*=}"
    case "$side" in feature|source) ;; *) bad="$bad $spec(쪽은 feature|source)";; esac
    printf '%s\n' "$FINALIZE_CONFLICT_FILES" | grep -qxF -- "$path" || bad="$bad $path(충돌 경로가 아님)"
    printf '%s' "$listed" | grep -qxF -- "$path" && bad="$bad $path(두 번 지정)"
    listed="$listed$path"$'\n'
  done <<< "$FINALIZE_RESOLVE_CONFLICTS"
  while IFS= read -r path; do
    [ -z "$path" ] || printf '%s' "$listed" | grep -qxF -- "$path" || missing="$missing $path"
  done <<< "$FINALIZE_CONFLICT_FILES"
  [ -z "$bad$missing" ] || { echo "[FAIL] --resolve-conflict 지정이 충돌 집합과 맞지 않음:${bad:+ 잘못된 지정$bad}${missing:+ / 지정 안 한 충돌$missing} — 아무것도 쓰지 않았다" >&2; return 1; }
  gitdir="$(git -C "$FEATURE_SOURCE_ROOT" rev-parse --absolute-git-dir)" || return 1
  idx="$gitdir/feature-resolve.index.$$"
  GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" read-tree "$FINALIZE_MERGE_TREE" || { rm -f "$idx"; return 1; }
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    path="${spec%=*}"; side="${spec##*=}"
    tree="$FINALIZE_FEATURE_TREE"; [ "$side" = feature ] || tree="$FINALIZE_SOURCE_TREE"
    entry="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$tree" -- "$path")"
    if [ -n "$entry" ]; then
      GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" update-index --add --cacheinfo "$(printf '%s' "$entry" | awk '{print $1}')" "$(printf '%s' "$entry" | awk '{print $3}')" "$path" || { rm -f "$idx"; return 1; }
    else
      GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" update-index --force-remove -- "$path" || { rm -f "$idx"; return 1; }
    fi
    res="$(jq -c --arg p "$path" --arg s "$side" --arg b "$(printf '%s' "$entry" | awk '{print $3}')" '. + [{path:$p, side:$s, blob:(if $b == "" then null else $b end)}]' <<< "$res")"
  done <<< "$FINALIZE_RESOLVE_CONFLICTS"
  FINALIZE_MERGE_TREE="$(GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" write-tree)" || { rm -f "$idx"; return 1; }
  rm -f "$idx"
  FINALIZE_CONFLICT_RESOLUTIONS="$res"; FINALIZE_RESOLVED_CONFLICTS="$FINALIZE_CONFLICT_FILES"; FINALIZE_CONFLICT_FILES=""
  echo "[apply-unapproved] 충돌 해결(사용자 지정): $(jq -r '[.[] | "\(.path)=\(.side)"] | join(", ")' <<< "$res") → 결과 tree $FINALIZE_MERGE_TREE"
}

# 미승인 반영 계획(읽기 전용 — 원본·index·worktree·archive 를 쓰지 않는다)
feature_finalize_unapproved_plan() { # merge-rc
  local id; id="$(jq -r .feature "$FEATURE_META")"
  echo "[apply-unapproved PLAN] feature $id — 리뷰 미승인 / 사용자 수용(ACCEPT_CURRENT) / 아직 반영 안 함"
  (cd "$FEATURE_ROOT" && user_acceptance_summary | sed 's/^/  수용: /')
  echo "  원본 $FEATURE_SOURCE_ROOT — HEAD $(git -C "$FEATURE_SOURCE_ROOT" rev-parse --short HEAD), index 는 쓰지 않는다(staged 변경 보존), 커밋·push 없음"
  echo "  B(bootstrap) $FINALIZE_BASE_TREE / O(원본 지금) $FINALIZE_SOURCE_TREE / F(검사한 피처 tree) $FINALIZE_FEATURE_TREE"
  if [ "$1" = 2 ]; then
    echo "  병합: 충돌 — 경로:"; printf '%s\n' "$FINALIZE_CONFLICT_FILES" | sed 's/^/    /'
    return 0
  fi
  echo "  병합 결과 R $FINALIZE_MERGE_TREE — $( [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_FEATURE_TREE" ] && echo "F 와 같다(검사한 코드 그대로 반영)" || echo "F 와 다르다(원본의 다른 변경과 합쳐진다 — 합친 결과는 검사하지 않았다)")"
  echo "  원본에서 바뀔 경로(O → R):"
  git -C "$FEATURE_SOURCE_ROOT" diff-tree -r --name-status --no-renames "$FINALIZE_SOURCE_TREE" "$FINALIZE_MERGE_TREE" | sed 's/^/    /'
  echo "  반영 뒤: finalize 기록 APPLIED_UNAPPROVED, worktree·브랜치·archive 보존(정리 안 함)"
}

# finalize.json 갱신: status + updated_at + 선택 jq 갱신식
feature_finalize_record() { # status [jq-expr]
  jq --arg status "$1" --arg now "$(date '+%FT%T%z')" ".status=\$status | .updated_at=\$now | ${2:-.}" "$FINALIZE_RECORD" > "$FINALIZE_RECORD.tmp" \
    && mv "$FINALIZE_RECORD.tmp" "$FINALIZE_RECORD" || { echo "[FAIL] finalize.json 기록 실패: $FINALIZE_RECORD" >&2; return 1; }
}

# archive: 원본 반영·worktree 삭제보다 먼저. 실패하면 finalize 중단(원본·worktree 불변). 결과: FINALIZE_ARCHIVE_DIR FINALIZE_RECORD
feature_finalize_archive() {
  local id src="$FEATURE_SOURCE_ROOT" dir stamp conflicts_json runtime
  runtime="$(binding_object "$FEATURE_ROOT")" || return 1   # worktree 를 지운 뒤에도 이 피처의 버전을 찾는다
  id="$(jq -r .feature "$FEATURE_META")"
  stamp="$(date '+%Y%m%d-%H%M%S')"; dir="$(feature_finalize_archive_dir "$src" "$id")/$stamp"
  [ ! -e "$dir" ] || dir="$dir-$$"
  mkdir -p "$dir" || { echo "[FAIL] archive 디렉터리 생성 실패: $dir" >&2; return 1; }
  conflicts_json="$(printf '%s' "${FINALIZE_CONFLICT_FILES:-}" | jq -R -s 'split("\n") | map(select(length > 0))')"
  jq --arg base "$FINALIZE_BASE_TREE" --arg feat "$FINALIZE_FEATURE_TREE" --arg src_tree "$FINALIZE_SOURCE_TREE" --arg merge "${FINALIZE_MERGE_TREE:-}" \
     --argjson conflicts "$conflicts_json" --arg now "$(date '+%FT%T%z')" \
     --arg approval "$(feature_finalize_approval_kind)" --argjson runtime "$runtime" \
     '. + {archived_at:$now, approval:$approval, base_tree:$base, feature_tree:$feat, source_before_tree:$src_tree, merge_tree:(if $merge=="" then null else $merge end), conflict_files:$conflicts}
      + (if $runtime == null then {} else {runtime:$runtime} end)' \
     "$FEATURE_META" > "$dir/manifest.json" || { echo "[FAIL] manifest.json 기록 실패" >&2; return 1; }
  # 피처 delta B→F. binary 포함, rename 감지 없음(적용·복구가 경로 단위로 단순하도록)
  git -C "$src" diff-tree -r -p --binary --no-renames "$FINALIZE_BASE_TREE" "$FINALIZE_FEATURE_TREE" > "$dir/feature.patch" \
    || { echo "[FAIL] feature.patch 기록 실패" >&2; return 1; }
  cp -R "$FEATURE_ROOT/$WORK_DIR" "$dir/agent-work" || { echo "[FAIL] worktree .agent-work 보존 실패" >&2; return 1; }
  FINALIZE_ARCHIVE_DIR="$dir"; FINALIZE_RECORD="$dir/finalize.json"
  jq -n --argjson version "$FEATURE_FINALIZE_VERSION" --arg feature "$id" --arg branch "$FEATURE_BRANCH" --arg worktree "$FEATURE_ROOT" \
     --arg source_root "$src" --arg main_root "$FEATURE_MAIN_ROOT" --arg head "$(git -C "$src" rev-parse HEAD 2>/dev/null || true)" \
     --arg created "$(jq -r '.created_at // empty' "$FEATURE_META")" \
     --arg base "$FINALIZE_BASE_TREE" --arg feat "$FINALIZE_FEATURE_TREE" --arg src_tree "$FINALIZE_SOURCE_TREE" --arg merge "${FINALIZE_MERGE_TREE:-}" \
     --argjson conflicts "$conflicts_json" --arg now "$(date '+%FT%T%z')" --arg approval "$(feature_finalize_approval_kind)" \
     --argjson acceptance "$(feature_finalize_acceptance_json)" --argjson merge_verification "${FINALIZE_MERGE_VERIFY:-null}" --argjson runtime "$runtime" \
     '{version:$version, feature:$feature, branch:$branch, worktree:$worktree, source_root:$source_root, main_root:$main_root, head:$head,
       approval:$approval, acceptance:$acceptance, merge_verification:$merge_verification,
       bootstrap_created_at:$created, base_tree:$base, feature_tree:$feat, source_before_tree:$src_tree,
       merge_tree:(if $merge=="" then null else $merge end), source_after_tree:null, conflict_files:$conflicts,
       status:"PENDING", cleanup:{worktree_removed:false, branch_deleted:false, error:null}, finalized_at:null, updated_at:$now}
      + (if $runtime == null then {} else {runtime:$runtime} end)' \
     > "$FINALIZE_RECORD.tmp" && mv "$FINALIZE_RECORD.tmp" "$FINALIZE_RECORD" || { echo "[FAIL] finalize.json 생성 실패" >&2; return 1; }
  echo "[finalize] archive: $dir (manifest.json, feature.patch, finalize.json, agent-work/)"
}

# 반영 근거: APPROVED(리뷰 APPROVE + verify — DONE) / USER_ACCEPTED_UNAPPROVED(리뷰 미승인, 사용자 수용 + 모델 없는 최종 검사). 같은 엔진, 다른 사실.
feature_finalize_approval_kind() { [ "${FINALIZE_MODE:-approved}" = unapproved ] && echo USER_ACCEPTED_UNAPPROVED || echo APPROVED; }
feature_finalize_acceptance_json() { # 미승인 모드: 수용 기록의 결속 정보 + 병합 결과 검증 여부 / 정상 모드: null
  [ "${FINALIZE_MODE:-approved}" = unapproved ] || { echo null; return 0; }
  jq -c --arg merge "${FINALIZE_MERGE_TREE:-}" --arg feat "$FINALIZE_FEATURE_TREE" --arg accepted "${FINALIZE_ACCEPT_MERGE:-}" \
    '{escalation_id, resolution_sha256, review_sha256, review_status, user_acceptance, verification, unresolved_issue_ids:[.unresolved_issues[].id], tree,
      merge_verification:(if $merge == $feat then "SAME_AS_VERIFIED_TREE" elif $accepted != "" and $accepted == $merge then "NOT_RUN_USER_ACCEPTED_MERGE" else "NOT_RUN" end),
      conflict_resolutions:$resolutions}' --argjson resolutions "${FINALIZE_CONFLICT_RESOLUTIONS:-[]}" \
    "$FEATURE_ROOT/$WORK_DIR/user-acceptance.json"
}

# merge 결과 R 을 원본 working tree 에 materialize. 임시 index 에 O 를 읽고 O→R 두 tree merge 로 working tree 만 갱신한다 —
# 실제 index 는 읽지도 쓰지도 않는다. unpack-trees 는 쓰기 전에 모든 경로를 검사하므로 거부되면 아무것도 바뀌지 않는다.
feature_finalize_materialize_source() { # O R
  local src="$FEATURE_SOURCE_ROOT" idx gitdir rc=0
  gitdir="$(git -C "$src" rev-parse --absolute-git-dir)" || return 1
  idx="$gitdir/feature-finalize.index.$$"
  rm -f "$idx"
  GIT_INDEX_FILE="$idx" git -C "$src" read-tree "$1" \
    && GIT_INDEX_FILE="$idx" git -C "$src" update-index -q --refresh >/dev/null \
    && GIT_INDEX_FILE="$idx" git -C "$src" read-tree -m -u "$1" "$2" || rc=1
  rm -f "$idx"
  return "$rc"
}

# 병합 결과 M(FINALIZE_MERGE_TREE)의 격리 검사 — 정상 verify 와 같은 명령·한도(RISK_VERIFY_CMD → TEST_CMD+LINT_CMD, VERIFY_TIMEOUT_SEC), 모델 0회.
# 사본은 원본 저장소의 임시 detached worktree(TMPDIR)다 — 원본 working tree·실제 index·피처 worktree 의 추적 파일은 쓰지 않는다.
# 의존성: F 를 검사한 환경인 피처 worktree 의 gitignore 대상(최상위 항목) 중 M 에서도 ignored 인 것만 symlink 로 건다(복사하지 않는다 — 비밀 파일 사본을 만들지 않는다).
#   스킬 런타임의 빌드 산출물(runtime_artifact_build_output)은 걸지 않는다 — 검사가 그것을 바꾸면 피처 worktree 의 원본이 바뀐다.
#   상위 디렉터리째 ignored 여도(`.claude/` 등) 산출물이 같이 걸리지 않게 그 경로만 항목별로 나눠 건다.
# 결과: FINALIZE_MERGE_VERIFY(JSON) / 반환 0 PASS · 20 FAIL · 30 검사 불가(INCONCLUSIVE·TIMEOUT·위험도 판정 불가·검사가 사본을 바꿈) · 1 사본 준비 실패
feature_finalize_verify_merge() {
  local src="$FEATURE_SOURCE_ROOT" tmp vwt log limit rv_rc=0 risk=SKIPPED status before after entry links=() queue=() qi=0 child deps="" unlinked="" diff_paths extra rc
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/feature-merge-verify.XXXXXX")" || return 1
  tmp="$(cd "$tmp" && pwd -P)"; vwt="$tmp/m"
  mkdir -p "$src/$WORK_DIR/merge-verify" || { rm -rf "$tmp"; return 1; }
  log="$src/$WORK_DIR/merge-verify/$(date '+%Y%m%d-%H%M%S')-${FINALIZE_MERGE_TREE:0:12}.log"; [ ! -e "$log" ] || log="${log%.log}-$$.log"
  if ! git -C "$src" worktree add -q --detach --no-checkout "$vwt" HEAD >/dev/null 2>&1 || ! feature_worktree_materialize "$vwt" "$FINALIZE_MERGE_TREE" >/dev/null; then
    echo "[FAIL] 병합 결과 검사용 임시 worktree 준비 실패($vwt)" >&2
    git -C "$src" worktree remove --force "$vwt" >/dev/null 2>&1; rm -rf "$tmp"; return 1
  fi
  while IFS= read -r -d '' entry; do queue+=("$entry"); done < <(git -C "$FEATURE_ROOT" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null)
  while [ "$qi" -lt "${#queue[@]}" ]; do
    entry="${queue[$qi]}"; qi=$((qi + 1))
    case "${entry%/}" in ''|"$WORK_DIR"|"$WORK_DIR"/*|.git|.git/*) continue;; esac
    [ ! -e "$vwt/${entry%/}" ] && [ ! -L "$vwt/${entry%/}" ] || continue
    git -C "$vwt" check-ignore -q -- "$entry" || continue
    entry="${entry%/}"
    if runtime_artifact_build_output "$FEATURE_ROOT" "$entry"; then unlinked="$unlinked$entry"$'\n'; continue; fi
    if runtime_artifact_build_output_parent "$FEATURE_ROOT" "$entry"; then
      mkdir -p "$vwt/$entry"
      for child in "$FEATURE_ROOT/$entry"/* "$FEATURE_ROOT/$entry"/.[!.]* "$FEATURE_ROOT/$entry"/..?*; do
        [ -e "$child" ] || [ -L "$child" ] || continue
        child="$entry/${child##*/}"; [ ! -d "$FEATURE_ROOT/$child" ] || child="$child/"
        queue+=("$child")
      done
      continue
    fi
    mkdir -p "$(dirname "$vwt/$entry")" && ln -s "$FEATURE_ROOT/$entry" "$vwt/$entry" && links+=("$vwt/$entry") && deps="$deps$entry"$'\n'
  done
  before="$(cd "$vwt" && snapshot_worktree_tree)" || before=""
  limit="${VERIFY_TIMEOUT_SEC:-3600}"
  TEST_OUTCOME=NOT_RUN; TEST_OUTCOME_CAUSE=""; BOUNDED_EXIT_CODE=""; risk=NOT_RUN
  if [ -n "$before" ]; then
    if ! diff_paths="$(git -C "$src" diff-tree -r -z --name-only --no-renames "$FINALIZE_MERGE_TREE" "$before" | tr '\0' '\n')"; then
      echo "[finalize] 병합 결과 검사 사본과 M($FINALIZE_MERGE_TREE) 비교 실패 — 검사하지 않는다" >&2
      before=""; TEST_OUTCOME_CAUSE=check_tree_compare_failed
    elif [ -n "$diff_paths" ]; then
      extra="$(grep -cvxF -f <(printf '%s' "$deps") <<<"$diff_paths")" || [ "$?" = 1 ] || extra=error
      if [ "$extra" != 0 ]; then
        echo "[finalize] 병합 결과 검사 사본이 M($FINALIZE_MERGE_TREE)과 다르다(연결한 ignored 입력 밖의 차이 $extra) — 검사하지 않는다" >&2
        before=""; TEST_OUTCOME_CAUSE=check_tree_mismatch
      fi
    fi
  fi
  if [ -n "$before" ]; then
    rv_rc=0; (cd "$vwt" && risk_verify_run "finalize merge-verify ${FINALIZE_MERGE_TREE:0:12}") || rv_rc=$?
    case "$rv_rc" in 0) risk=PASS;; 10) risk=SKIPPED;; 20) risk=VIOLATION;; 30) risk=ERROR;; 40) risk=NEEDS_USER;; *) risk=HELPER_FAILED;; esac
  fi
  if [ "$risk" = PASS ] || [ "$risk" = SKIPPED ]; then
    echo "[finalize] 병합 결과 검사: $TEST_CMD → $LINT_CMD (사본 $vwt, 한도 ${limit}s, 로그 $log)"
    bounded_group_run finalize-merge-verify "$limit" 10 "${log%.log}.timeout" "$log" "$vwt" \
      bash -c 'trap : TERM; bash -c "$1" && { echo "[$(date "+%F %T")] [finalize] 린트: $2"; bash -c "$2"; }' verify "$TEST_CMD" "$LINT_CMD"
    test_outcome_classify
  fi
  after="$(cd "$vwt" && snapshot_worktree_tree)" || after=""
  case "$risk:$TEST_OUTCOME" in
    *:PASS) status=PASS;;
    VIOLATION:*|*:FAIL) status=FAIL;;
    *) status=INCONCLUSIVE;;
  esac
  if [ "$status" = PASS ] && { [ -z "$before" ] || [ "$before" != "$after" ]; }; then status=INCONCLUSIVE; TEST_OUTCOME_CAUSE="${TEST_OUTCOME_CAUSE:-check_modified_tree}"; fi
  [ "${#links[@]}" = 0 ] || rm -f "${links[@]}"
  git -C "$src" worktree remove --force "$vwt" >/dev/null 2>&1 || echo "[WARN] 병합 결과 검사용 임시 worktree 제거 실패: $vwt — git worktree prune 으로 정리" >&2
  rm -rf "$tmp"
  FINALIZE_MERGE_VERIFY="$(jq -nc --arg status "$status" --arg merge "$FINALIZE_MERGE_TREE" --arg base "$FINALIZE_BASE_TREE" --arg source "$FINALIZE_SOURCE_TREE" \
    --arg feature "$FINALIZE_FEATURE_TREE" --arg risk "$risk" --arg outcome "$TEST_OUTCOME" --arg cause "$TEST_OUTCOME_CAUSE" --arg exit "${BOUNDED_EXIT_CODE:-}" \
    --arg log "$log" --arg test_cmd "$TEST_CMD" --arg lint_cmd "$LINT_CMD" --arg risk_cmd "${RISK_VERIFY_CMD:-}" --argjson limit "$limit" \
    --argjson deps "$(printf '%s' "$deps" | jq -R -s 'split("\n") | map(select(length > 0))')" \
    --argjson unlinked "$(printf '%s' "$unlinked" | jq -R -s 'split("\n") | map(select(length > 0))')" --arg now "$(date '+%FT%T%z')" \
    '{status:$status, merge_tree:$merge, base_tree:$base, source_tree:$source, feature_tree:$feature,
      risk_verify:$risk, test_lint:{status:$outcome, cause:(if $cause == "" then null else $cause end), exit_code:(if $exit == "" then null else ($exit|tonumber) end)},
      commands:{risk_verify:$risk_cmd, test:$test_cmd, lint:$lint_cmd}, timeout_sec:$limit, log:$log,
      environment:{copy:"temporary detached worktree of M (tracked + untracked snapshot)", ignored_inputs_symlinked_from_feature_worktree:$deps, build_outputs_not_linked:$unlinked}, verified_at:$now}')"
  echo "[finalize] 병합 결과 검사 $status — 위험도 검증 $risk, TEST+LINT $TEST_OUTCOME${TEST_OUTCOME_CAUSE:+($TEST_OUTCOME_CAUSE)}, 로그 $log"
  case "$status" in PASS) rc=0;; FAIL) rc=20;; *) rc=30;; esac
  return "$rc"
}

# 테스트 전용 seam: FEATURE_FINALIZE_DEBUG_HOOK 을 FEATURE_FINALIZE_DEBUG_AT(기본 pre-apply) 지점에서 원본 루트에서 실행한다
feature_finalize_debug_point() { # pre-apply | applying | applied
  [ -n "${FEATURE_FINALIZE_DEBUG_HOOK:-}" ] && [ "${FEATURE_FINALIZE_DEBUG_AT:-pre-apply}" = "$1" ] || return 0
  (cd "$FEATURE_SOURCE_ROOT" && eval "$FEATURE_FINALIZE_DEBUG_HOOK")
}

# 원본 반영(APPLYING 기록 → materialize → 결과 tree 대조). 0: FINALIZE_AFTER_TREE = R / 1: 원본 불변 거부(FAILED) / 2: 원본이 바뀐 채 R 이 아님(APPLY_INCOMPLETE)
feature_finalize_apply() { # from-tree(지금 원본) R
  local from="$1" to="$2" after
  feature_finalize_record APPLYING ".apply_from_tree=\"$from\"" || return 1
  feature_finalize_debug_point applying
  if ! feature_finalize_materialize_source "$from" "$to"; then
    after="$(cd "$FEATURE_SOURCE_ROOT" && snapshot_worktree_tree || echo '?')"
    if [ "$after" = "$from" ]; then
      feature_finalize_record FAILED ".source_after_tree=\"$after\" | .cleanup.error=\"materialize 거부 — 원본 불변\"" || true
      echo "[FAIL] 원본 materialize 거부됨 — 원본은 바뀌지 않았다(tree $after). worktree·브랜치 유지. 기록: $FINALIZE_RECORD" >&2
      return 1
    fi
    feature_finalize_record APPLY_INCOMPLETE ".source_after_tree=\"$after\" | .cleanup.error=\"materialize 도중 실패\"" || true
    echo "[APPLY_INCOMPLETE] 원본 materialize 가 도중에 실패 — 원본 tree 가 $from 에서 $after 로 바뀌었다. 자동 원복하지 않는다. 같은 명령으로 재실행하면 원본을 기록과 경로 단위로 대조해 남은 경로만 잇거나 멈춘다. archive: $FINALIZE_ARCHIVE_DIR" >&2
    return 2
  fi
  feature_finalize_debug_point applied
  after="$(cd "$FEATURE_SOURCE_ROOT" && snapshot_worktree_tree)" || return 1
  if [ "$after" != "$to" ]; then
    feature_finalize_record APPLY_INCOMPLETE ".source_after_tree=\"$after\" | .cleanup.error=\"적용 결과가 기대 merge tree 와 다름\"" || true
    echo "[APPLY_INCOMPLETE] 적용 결과 검증 실패 — 기대 merge tree $to / 실제 원본 tree $after. 자동 원복하지 않는다(사용자 변경을 추측해 지우지 않는다). worktree·브랜치·archive 유지: $FINALIZE_ARCHIVE_DIR" >&2
    return 2
  fi
  FINALIZE_AFTER_TREE="$after"
}

# 반영이 끝난 뒤의 기록·정리(정상: APPLIED → 정리 → FINALIZED / 미승인: APPLIED_UNAPPROVED, 정리 없음)
feature_finalize_after_apply() { # id after-tree
  local id="$1" after_tree="$2"
  if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
    feature_finalize_record APPLIED_UNAPPROVED ".source_after_tree=\"$after_tree\"" || return 1
    (cd "$FEATURE_ROOT" && jq --arg rec "$FINALIZE_RECORD" --arg after "$after_tree" '.apply_status="APPLIED_UNAPPROVED" | .apply_record=$rec | .source_after_tree=$after' "$WORK_DIR/user-acceptance.json" > "$WORK_DIR/user-acceptance.json.tmp" \
      && mv "$WORK_DIR/user-acceptance.json.tmp" "$WORK_DIR/user-acceptance.json") || echo "[WARN] 수용 기록에 반영 상태를 남기지 못했다 — 반영 사실은 $FINALIZE_RECORD 에 있다" >&2
    echo "[apply-unapproved] APPLIED_UNAPPROVED — 리뷰 미승인 / 사용자 수용 / 원본 반영 완료(커밋 없음, index 불변) — 원본 tree $after_tree. worktree·브랜치·archive 는 보존한다(정리는 사용자가 따로 정한다). 기록: $FINALIZE_RECORD"
    return 0
  fi
  feature_finalize_record APPLIED ".source_after_tree=\"$after_tree\"" || return 1
  echo "[finalize] 원본 반영 완료 (커밋 없음, index 불변) — 원본 tree $after_tree"
  if feature_finalize_cleanup; then
    feature_finalize_record FINALIZED ".finalized_at=\$now" || return 1
    echo "[finalize] FINALIZED — feature $id: worktree $FEATURE_ROOT 제거, 브랜치 $FEATURE_BRANCH 삭제. 원본에는 커밋되지 않은 working tree 변경으로 남아 있다. 기록: $FINALIZE_RECORD"
    return 0
  fi
  feature_finalize_record APPLIED_CLEANUP_INCOMPLETE ".cleanup.error=$(printf '%s' "$FINALIZE_CLEANUP_ERROR" | jq -R .)" || return 1
  echo "[FAIL] APPLIED_CLEANUP_INCOMPLETE — 원본 반영은 성공했고 되돌리지 않는다. 정리 실패: $FINALIZE_CLEANUP_ERROR. 원인 해소 후 같은 명령으로 정리만 재시도(delta 재적용 없음). 기록: $FINALIZE_RECORD" >&2
  return 2
}

# 반영 도중 끊긴 기록(APPLYING·APPLY_INCOMPLETE)의 재실행 — 지금 원본을 기록의 O(source_before_tree)·R(merge_tree)과 경로 단위로 대조한다.
#   원본 = R            → 반영은 끝났다. 재적용 없이 기록·정리만 잇는다
#   원본 = O            → 반영되지 않았다. 기록을 ABANDONED 로 닫고 새로 진행(반환 3)
#   O→R 경로마다 O 또는 R 이고 그 밖은 O 그대로 → 일부 반영. 남은 경로만 반영한다(이미 옮긴 delta 중복 없음)
#   그 밖(다른 내용·범위 밖 변경)  → APPLY_INCOMPLETE 로 멈춘다(exit 2). 원본을 되돌리지 않는다
# 피처 tree 가 기록과 다르거나 게이트(러너·DONE·승인 지문·수용 기록)를 못 지나면 거부(1).
feature_finalize_resume() { # id record
  local id="$1" rec="$2" before merge feat cur p ob mb cb targets applied="" pending="" other="" rc=0
  before="$(jq -r '.source_before_tree // empty' "$rec")"; merge="$(jq -r '.merge_tree // empty' "$rec")"; feat="$(jq -r '.feature_tree // empty' "$rec")"
  [ -n "$before" ] && [ -n "$merge" ] && [ -n "$feat" ] || { echo "[FAIL] 반영 기록($rec)에 O/R/F tree 가 없다 — 실제 상태를 대조할 수 없다. 사람이 확인" >&2; return 1; }
  feature_worktree_validate_finalize || return 1
  [ "$FINALIZE_FEATURE_TREE" = "$feat" ] \
    || { echo "[FAIL] 반영 도중 끊긴 기록($rec)의 피처 tree(${feat:0:12})와 지금 worktree(${FINALIZE_FEATURE_TREE:0:12})가 다르다 — 이어서 반영하지 않는다. 사람이 확인" >&2; return 1; }
  cur="$FINALIZE_SOURCE_TREE"
  FINALIZE_RECORD="$rec"; FINALIZE_ARCHIVE_DIR="$(dirname "$rec")"; FINALIZE_MERGE_TREE="$merge"; FINALIZE_SOURCE_TREE="$before"
  targets="$(git -C "$FEATURE_SOURCE_ROOT" diff-tree -r -z --name-only --no-renames "$before" "$merge" | tr '\0' '\n')"
  if [ "$cur" != "$merge" ] && [ "$cur" != "$before" ]; then
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      ob="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$before" -- "$p" | awk '{print $1, $3}')"
      mb="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$merge" -- "$p" | awk '{print $1, $3}')"
      cb="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$cur" -- "$p" | awk '{print $1, $3}')"
      if [ "$cb" = "$mb" ]; then applied="$applied$p"$'\n'
      elif [ "$cb" = "$ob" ]; then pending="$pending$p"$'\n'
      else other="$other$p"$'\n'; fi
    done <<< "$targets"
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      printf '%s\n' "$targets" | grep -qxF -- "$p" || other="$other$p (반영 대상 밖)"$'\n'
    done < <(git -C "$FEATURE_SOURCE_ROOT" diff-tree -r -z --name-only --no-renames "$before" "$cur" | tr '\0' '\n')
  fi
  if [ "${FINALIZE_PLAN_ONLY:-0}" = 1 ]; then
    echo "[apply-unapproved PLAN] feature $id — 이전 반영이 도중에 끊겼다(기록 $rec, $(jq -r .status "$rec")). 읽기만 했다 — 원본·기록을 쓰지 않았다"
    if [ "$cur" = "$before" ]; then
      echo "  원본 = 반영 전 tree — 반영 명령은 이 기록을 ABANDONED 로 닫고 처음부터 진행한다. 그 계획:"
      return 3
    fi
    if [ "$cur" = "$merge" ]; then
      echo "  원본 = 기록된 반영 결과(${merge:0:12}) — 반영 명령은 delta 를 다시 적용하지 않고 기록만 잇는다"
    elif [ -n "$other" ]; then
      echo "  반영 전(O)도 결과(R)도 아닌 경로가 있다 — 반영 명령은 이어서 반영하지 않고 멈춘다(APPLY_INCOMPLETE)"
    else
      echo "  일부만 반영됐다 — 반영 명령은 남은 경로만 반영한다"
    fi
    [ -z "$other" ] || printf '%s' "$other" | sed 's/^/    다른 내용: /'
    [ -z "$applied" ] || printf '%s' "$applied" | sed 's/^/    반영됨: /'
    [ -z "$pending" ] || printf '%s' "$pending" | sed 's/^/    남은 경로: /'
    return 0
  fi
  if [ "$cur" = "$merge" ]; then
    echo "[finalize] 이전 반영이 원본에 끝까지 들어가 있다(원본 = merge tree ${merge:0:12}, 기록 $rec) — delta 를 다시 적용하지 않고 기록·정리만 잇는다"
    feature_finalize_after_apply "$id" "$cur"; return $?
  fi
  if [ "$cur" = "$before" ]; then
    feature_finalize_record ABANDONED ".cleanup.error=\"반영 도중 중단 — 재실행 때 원본이 반영 전 tree 그대로임을 확인\"" || return 1
    echo "[finalize] 이전 반영 시도는 원본을 바꾸지 않았다(원본 = 반영 전 tree, 기록 $rec → ABANDONED) — 처음부터 다시 진행한다"
    return 3
  fi
  if [ -n "$other" ]; then
    feature_finalize_record APPLY_INCOMPLETE ".recovery={applied:$(printf '%s' "$applied" | jq -R -s 'split("\n")|map(select(length>0))'), pending:$(printf '%s' "$pending" | jq -R -s 'split("\n")|map(select(length>0))'), other:$(printf '%s' "$other" | jq -R -s 'split("\n")|map(select(length>0))'), source_tree:\"$cur\"}" || true
    echo "[APPLY_INCOMPLETE] 반영 도중 끊긴 기록($rec)과 지금 원본이 맞지 않는다 — 반영 전(O)도 결과(R)도 아닌 경로가 있다. 이어서 반영하지 않고 되돌리지도 않는다. 사람이 확인:" >&2
    printf '%s' "$other" | sed 's/^/  다른 내용: /' >&2
    [ -z "$applied" ] || printf '%s' "$applied" | sed 's/^/  반영됨: /' >&2
    [ -z "$pending" ] || printf '%s' "$pending" | sed 's/^/  미반영: /' >&2
    echo "  원본 쪽을 O 또는 R 의 내용으로 정리한 뒤 같은 명령을 다시 실행하면 이어서 반영한다. archive: $FINALIZE_ARCHIVE_DIR" >&2
    return 2
  fi
  echo "[finalize] 이전 반영이 일부만 들어갔다 — 반영됨 $(printf '%s' "$applied" | grep -c .)개 / 남은 경로 $(printf '%s' "$pending" | grep -c .)개만 반영한다(기록 $rec)"
  feature_finalize_apply "$cur" "$merge" || return $?
  feature_finalize_after_apply "$id" "$FINALIZE_AFTER_TREE"
}

# 기존 반영(정상 finalize·미승인 반영·러너 밖 수동 반영 archive)과 지금 원본의 읽기 전용 대조(goal 71 R57).
# 원본 working tree·실제 index·worktree·archive 를 쓰지 않고 delta 를 다시 적용하지 않는다(지금 원본 tree 를 계산하려고 git object 만 만든다).
# 피처 delta(B→F)의 경로마다 지금 원본이 F 내용(있음)·B 내용(없음)·그 밖(달라짐)인지, 그리고 반영 결과(merge tree) 이후 피처 delta 밖에서 바뀐 경로를 나눈다.
# 판정: APPLIED_INTACT(원본 = 기록된 반영 결과) / FEATURE_DELTA_PRESENT(피처 delta 는 모두 있고 그 밖이 바뀜) / NOT_APPLIED(하나도 없음) / UNDETERMINED(섞임 — 사람이 확인)
feature_finalize_diagnose() { # id [archive-dir] [source-root]
  local id="$1" dir="${2:-}" src="${3:-}" man base feat merge cur p fb bb cb delta present="" absent="" diverged="" later="" verdict t
  [ -n "$src" ] || src="$(git rev-parse --show-toplevel)" || return 1
  if [ -z "$dir" ]; then
    dir="$(ls -1d "$(feature_finalize_archive_dir "$src" "$id")"/*/ 2>/dev/null | sed 's|/$||' | sort | tail -1)" || dir=""
  fi
  [ -n "$dir" ] && [ -d "$dir" ] || { echo "[FAIL] feature $id 의 archive 가 없다: $(feature_finalize_archive_dir "$src" "$id")" >&2; return 1; }
  man="$dir/finalize.json"; [ -f "$man" ] || man="$dir/manifest.json"
  [ -f "$man" ] || { echo "[FAIL] archive 에 finalize.json·manifest.json 이 없다: $dir" >&2; return 1; }
  base="$(jq -r '.base_tree // .bootstrap_tree // empty' "$man")"; feat="$(jq -r '.feature_tree // empty' "$man")"; merge="$(jq -r '.merge_tree // empty' "$man")"
  for t in "$base" "$feat"; do
    [ -n "$t" ] && git -C "$src" cat-file -e "$t^{tree}" 2>/dev/null || { echo "[FAIL] archive 기록($man)의 B/F tree 를 읽을 수 없다(${t:-없음}) — 대조할 수 없다" >&2; return 1; }
  done
  [ -z "$merge" ] || git -C "$src" cat-file -e "$merge^{tree}" 2>/dev/null || merge=""
  cur="$(cd "$src" && snapshot_worktree_tree)" || { echo "[FAIL] 원본 snapshot 실패" >&2; return 1; }
  delta="$(git -C "$src" diff-tree -r -z --name-only --no-renames "$base" "$feat" | tr '\0' '\n')"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    fb="$(git --literal-pathspecs -C "$src" ls-tree "$feat" -- "$p" | awk '{print $1, $3}')"; bb="$(git --literal-pathspecs -C "$src" ls-tree "$base" -- "$p" | awk '{print $1, $3}')"
    cb="$(git --literal-pathspecs -C "$src" ls-tree "$cur" -- "$p" | awk '{print $1, $3}')"
    if [ "$cb" = "$fb" ]; then present="$present$p"$'\n'
    elif [ "$cb" = "$bb" ]; then absent="$absent$p"$'\n'
    else diverged="$diverged$p"$'\n'; fi
  done <<< "$delta"
  if [ -n "$merge" ]; then
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      printf '%s\n' "$delta" | grep -qxF -- "$p" || later="$later$p"$'\n'
    done < <(git -C "$src" diff-tree -r -z --name-only --no-renames "$merge" "$cur" | tr '\0' '\n')
  fi
  if [ -n "$merge" ] && [ "$cur" = "$merge" ]; then verdict=APPLIED_INTACT
  elif [ -z "$absent$diverged" ] && [ -n "$present" ]; then verdict=FEATURE_DELTA_PRESENT
  elif [ -z "$present$diverged" ]; then verdict=NOT_APPLIED
  else verdict=UNDETERMINED; fi
  echo "[finalize-diagnose] feature $id — 읽기 전용 대조(아무것도 쓰지 않고 다시 적용하지 않는다). archive $dir ($(basename "$man"), status $(jq -r '.status // "기록 없음(수동 archive)"' "$man"))"
  echo "  B ${base:0:12} / F ${feat:0:12} / 기록된 반영 결과 ${merge:0:12} / 지금 원본 ${cur:0:12}"
  echo "  피처 delta(B→F) $(printf '%s' "$present$absent$diverged" | grep -c .)경로: 원본에 있음 $(printf '%s' "$present" | grep -c .) / 없음(B 그대로) $(printf '%s' "$absent" | grep -c .) / 달라짐 $(printf '%s' "$diverged" | grep -c .)"
  [ -z "$absent" ] || printf '%s' "$absent" | sed 's/^/    없음: /'
  [ -z "$diverged" ] || printf '%s' "$diverged" | sed 's/^/    달라짐(F 도 B 도 아님 — 반영 뒤 수정·다른 세션·충돌 해결): /'
  if [ -n "$merge" ]; then
    echo "  반영 결과 이후 피처 delta 밖에서 바뀐 경로 $(printf '%s' "$later" | grep -c .)개(다른 세션·후속 작업 — 피처 소유가 아니다)"
    printf '%s' "$later" | head -20 | sed 's/^/    /'
  else
    echo "  기록에 반영 결과(merge tree)가 없어 피처 delta 밖 변경은 나누지 않았다"
  fi
  case "$verdict" in
    APPLIED_INTACT) echo "  판정 APPLIED_INTACT — 원본이 기록된 반영 결과 그대로다. 다시 적용하지 않는다";;
    FEATURE_DELTA_PRESENT) echo "  판정 FEATURE_DELTA_PRESENT — 피처 delta 는 모두 원본에 있고 그 뒤 다른 경로가 바뀌었다. 다시 적용하지 않는다. 지금 원본의 검사 결과는 이 archive 의 검사 기록으로 대신하지 않는다";;
    NOT_APPLIED) echo "  판정 NOT_APPLIED — 피처 delta 가 원본에 없다. 반영하려면 정식 경로(--finalize·--apply-unapproved)로"; ;;
    *) echo "  판정 UNDETERMINED — 피처 delta 일부만 있거나 달라진 경로가 있다. 자동으로 반영·원복하지 않는다. 위 경로를 사람이 확인";;
  esac
  FINALIZE_DIAGNOSE_VERDICT="$verdict"
}

# 원본 반영·검증·archive 기록이 끝난 뒤에만. 실패해도 반영은 되돌리지 않는다. 결과: FINALIZE_CLEANUP_ERROR
feature_finalize_cleanup() {
  local src="$FEATURE_SOURCE_ROOT" wt="$FEATURE_ROOT" branch="$FEATURE_BRANCH"
  FINALIZE_CLEANUP_ERROR=""
  if [ -e "$wt" ]; then
    if git -C "$src" worktree list --porcelain | grep -qx "worktree $wt"; then
      git -C "$src" worktree remove --force "$wt" || { FINALIZE_CLEANUP_ERROR="git worktree remove 실패: $wt"; return 1; }
    else
      FINALIZE_CLEANUP_ERROR="$wt 가 git worktree list 에 없어 제거하지 않음"; return 1
    fi
  fi
  feature_finalize_record "$(jq -r .status "$FINALIZE_RECORD")" '.cleanup.worktree_removed=true' || return 1
  if git -C "$src" rev-parse --verify -q "refs/heads/$branch" >/dev/null; then
    if git -C "$src" worktree list --porcelain | grep -qx "branch refs/heads/$branch"; then
      FINALIZE_CLEANUP_ERROR="브랜치 $branch 가 다른 worktree 에서 체크아웃돼 있어 삭제하지 않음"; return 1
    fi
    # worktree 는 이미 제거됐을 수 있으므로 feature.json 이 아니라 archive 의 finalize.json(같은 값이 기록됨)과 대조한다
    [ "$branch" = "$(jq -r .branch "$FINALIZE_RECORD")" ] || { FINALIZE_CLEANUP_ERROR="삭제 대상 브랜치($branch)가 finalize 기록의 브랜치와 다름"; return 1; }
    git -C "$src" branch -D "$branch" >/dev/null || { FINALIZE_CLEANUP_ERROR="git branch -D $branch 실패"; return 1; }
  fi
  feature_finalize_record "$(jq -r .status "$FINALIZE_RECORD")" '.cleanup.branch_deleted=true' || return 1
}

# 전체 흐름. 반환 0 FINALIZED / already finalized, 2 FINALIZE_CONFLICT 또는 APPLIED_CLEANUP_INCOMPLETE(사용자 확인 필요), 1 거부·오류(원본·worktree 불변)
feature_worktree_finalize() { # id [branch-override] [path-override]
  local id="$1" rc=0 vrc=0 rec="" rec_status="" rec_created="" src now_tree after_tree
  if feature_worktree_locate_existing "$id" "${2:-}" "${3:-}"; then :; else rc=$?; fi
  src="$(git rev-parse --show-toplevel)" || return 1
  # ---------- worktree 없음: 성공 기록이 있으면 already finalized, 없으면 거부(새 worktree 를 만들지 않는다) ----------
  if [ "$rc" = 2 ]; then
    rec="$(feature_finalize_latest_record "$src" "$id")" \
      || { echo "[FAIL] 피처 worktree 가 없고($FEATURE_WORKTREE_PATH) finalize 기록도 없다($(feature_finalize_archive_dir "$src" "$id")) — finalize 할 것이 없다. 새 worktree 를 만들지 않는다" >&2; return 1; }
    rec_status="$(jq -r .status "$rec")"
    case "$rec_status" in
      FINALIZED)
        echo "[finalize] already finalized — feature $id ($(jq -r .finalized_at "$rec"), 기록 $rec). delta 를 다시 적용하지 않는다"
        if feature_finalized_source_current "$id" "$src"; then :; else echo "[finalize] 위 사유로 finalize 결과와 지금 원본이 다르다 — 커밋 전 확인" >&2; fi
        return 0;;
      APPLIED_UNAPPROVED)
        if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
          echo "[apply-unapproved] already applied — feature $id 의 수용 결과는 이미 원본에 반영됐고(기록 $rec) 그 뒤 worktree 는 사용자가 정리했다. delta 를 다시 적용하지 않는다"; return 0
        fi
        echo "[FAIL] feature $id 의 마지막 반영은 리뷰 승인 없는 사용자 수용(APPLIED_UNAPPROVED, 기록 $rec)이다 — 정상 finalize 할 것이 없다. 새 worktree 를 만들지 않는다" >&2; return 1;;
      APPLIED|APPLIED_CLEANUP_INCOMPLETE)
        [ "${FINALIZE_MODE:-approved}" != unapproved ] \
          || { echo "[FAIL] feature $id 의 마지막 기록은 정상 finalize($rec_status, 기록 $rec)다 — 미승인 반영은 그 정리를 하지 않는다. 정리 재시도는 --finalize" >&2; return 1; }
        # 반영은 끝났고 worktree 도 없다 — 남은 브랜치 정리만 재시도
        FINALIZE_RECORD="$rec"; FEATURE_SOURCE_ROOT="$(jq -r .source_root "$rec")"; FEATURE_ROOT="$(jq -r .worktree "$rec")"; FEATURE_META="$rec"
        echo "[finalize] 이전 finalize 가 반영 후 정리 단계에서 멈춤($rec_status) — 정리만 재시도 (delta 재적용 없음)"
        if feature_finalize_cleanup; then
          feature_finalize_record FINALIZED ".finalized_at=\$now | .cleanup.error=null" || return 1
          echo "[finalize] FINALIZED — 정리 완료 (feature $id)"; return 0
        fi
        feature_finalize_record APPLIED_CLEANUP_INCOMPLETE ".cleanup.error=$(printf '%s' "$FINALIZE_CLEANUP_ERROR" | jq -R .)" || return 1
        echo "[FAIL] APPLIED_CLEANUP_INCOMPLETE — $FINALIZE_CLEANUP_ERROR. 원본 반영은 유지된다. 원인 해소 후 같은 명령으로 정리만 재시도" >&2; return 2;;
      *)
        echo "[FAIL] 피처 worktree 가 없고($FEATURE_WORKTREE_PATH) 마지막 finalize 기록은 $rec_status 다($rec) — 반영된 적이 없는데 worktree 가 사라졌다. 새 worktree 를 만들지 않는다. archive 의 feature.patch 로 사람이 복구" >&2; return 1;;
    esac
  fi
  [ "$rc" = 0 ] || return 1
  # ---------- 같은 lifecycle 의 이전 기록 ----------
  if rec="$(feature_finalize_latest_record "$src" "$id")"; then
    rec_status="$(jq -r .status "$rec")"; rec_created="$(jq -r '.bootstrap_created_at // empty' "$rec")"
    if [ -n "$rec_created" ] && [ "$rec_created" = "$(jq -r '.created_at // empty' "$FEATURE_META")" ]; then
      case "$rec_status" in
        APPLIED_UNAPPROVED)
          now_tree="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || return 1
          if [ "${FINALIZE_MODE:-approved}" = unapproved ] && [ "$now_tree" = "$(jq -r .feature_tree "$rec")" ]; then
            echo "[apply-unapproved] already applied — feature $id 의 수용 결과는 이미 원본에 반영됐다($(jq -r .updated_at "$rec"), 기록 $rec, 원본 tree $(jq -r .source_after_tree "$rec")). delta 를 다시 적용하지 않는다. 리뷰 승인은 여전히 없다"
            return 0
          fi
          echo "[FAIL] feature $id 의 수용 결과는 이미 미승인 반영됐다(기록 $rec) — $( [ "${FINALIZE_MODE:-approved}" = unapproved ] && echo "그 뒤 worktree 가 바뀌었다(반영 $(jq -r .feature_tree "$rec" | cut -c1-12) / 지금 ${now_tree:0:12}). 다시 반영하지 않는다 — 사람이 확인" || echo "정상 finalize 로 다시 반영·정리하지 않는다(리뷰 승인 없음). 정상 승인은 사용자가 따로 정한 절차로") " >&2; return 1;;
        APPLYING|APPLY_INCOMPLETE)
          if feature_finalize_resume "$id" "$rec"; then return 0; else rc=$?; fi
          [ "$rc" = 3 ] || return "$rc"
          rc=0;;
        FINALIZED)
          echo "[FAIL] feature $id 는 이미 finalize 됐는데($(jq -r .finalized_at "$rec")) 같은 worktree 가 다시 존재한다($FEATURE_ROOT) — 중복 적용 방지를 위해 아무것도 하지 않는다. 기록: $rec" >&2; return 1;;
        APPLIED|APPLIED_CLEANUP_INCOMPLETE)
          [ "${FINALIZE_MODE:-approved}" != unapproved ] \
            || { echo "[FAIL] feature $id 의 마지막 기록은 정상 finalize($rec_status, 기록 $rec)다 — 미승인 반영은 그 정리를 하지 않는다. 정리 재시도는 --finalize" >&2; return 1; }
          FINALIZE_RECORD="$rec"
          now_tree="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || return 1
          [ "$now_tree" = "$(jq -r .feature_tree "$rec")" ] \
            || { echo "[FAIL] 이전 finalize($rec_status)가 반영한 worktree tree($(jq -r .feature_tree "$rec"))와 지금 worktree($now_tree)가 다르다 — 반영 뒤 worktree 가 바뀌었으므로 정리하지 않는다. 사람이 확인" >&2; return 1; }
          echo "[finalize] 이전 finalize 가 반영 후 정리 단계에서 멈춤($rec_status) — 정리만 재시도 (delta 재적용 없음)"
          if feature_finalize_cleanup; then
            feature_finalize_record FINALIZED ".finalized_at=\$now | .cleanup.error=null" || return 1
            echo "[finalize] FINALIZED — 정리 완료 (feature $id)"; return 0
          fi
          feature_finalize_record APPLIED_CLEANUP_INCOMPLETE ".cleanup.error=$(printf '%s' "$FINALIZE_CLEANUP_ERROR" | jq -R .)" || return 1
          echo "[FAIL] APPLIED_CLEANUP_INCOMPLETE — $FINALIZE_CLEANUP_ERROR. 원본 반영은 유지된다" >&2; return 2;;
      esac
    fi
  fi
  # ---------- validate → merge 계산 → archive → 충돌 판정 → 반영 → 검증 → 정리 ----------
  feature_worktree_validate_finalize || return 1
  echo "[finalize] B(bootstrap) $FINALIZE_BASE_TREE / O(원본 지금) $FINALIZE_SOURCE_TREE / F(worktree 지금) $FINALIZE_FEATURE_TREE"
  if feature_finalize_compute_merge; then rc=0; else rc=$?; fi
  [ "$rc" != 1 ] || return 1
  if [ "${FINALIZE_MODE:-approved}" = unapproved ] && [ -n "${FINALIZE_RESOLVE_CONFLICTS:-}" ]; then
    if [ "$rc" != 2 ]; then echo "[FAIL] --resolve-conflict 를 받았지만 3-way 충돌이 없다 — 지정할 충돌이 없으면 빼고 다시 --plan" >&2; return 1; fi
    feature_finalize_resolve_conflicts || return 1
    rc=0
  fi
  if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
    feature_finalize_unapproved_plan "$rc"
    [ "${FINALIZE_PLAN_ONLY:-0}" != 1 ] || return 0
    [ "$rc" != 2 ] || { echo "[APPLY_CONFLICT] B/O/F 3-way 충돌 — 미승인 반영은 충돌을 자동 해결하지 않는다. 아무것도 쓰지 않았다(archive 없음). 원본 쪽 충돌 경로를 사용자가 정리한 뒤 다시 --plan" >&2; return 2; }
    if [ "$FINALIZE_MERGE_TREE" != "$FINALIZE_FEATURE_TREE" ] && [ "${FINALIZE_ACCEPT_MERGE:-}" != "$FINALIZE_MERGE_TREE" ]; then
      echo "[APPLY_MERGE_UNVERIFIED] 병합 결과($FINALIZE_MERGE_TREE)가 검사한 피처 tree($FINALIZE_FEATURE_TREE)와 다르다 — 원본의 다른 변경과 합친 코드는 검사하지 않았다. 아무것도 쓰지 않았다." >&2
      [ -z "${FINALIZE_ACCEPT_MERGE:-}" ] || echo "  --accept-merge 로 받은 tree($FINALIZE_ACCEPT_MERGE)는 지금 병합 결과가 아니다(원본이 바뀌었다) — 다시 --plan" >&2
      echo "  위 계획을 사용자에게 보이고, 검사 없이 그 병합 결과를 반영하기로 사용자가 정하면: feature-run.sh --feature $id --apply-unapproved --accept-merge $FINALIZE_MERGE_TREE" >&2
      return 2
    fi
  fi
  FINALIZE_MERGE_VERIFY=null
  if [ "${FINALIZE_MODE:-approved}" != unapproved ] && [ "$rc" = 0 ]; then
    if [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_SOURCE_TREE" ]; then FINALIZE_MERGE_VERIFY='{"status":"NO_SOURCE_CHANGE"}'
    elif [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_FEATURE_TREE" ]; then FINALIZE_MERGE_VERIFY='{"status":"SAME_AS_VERIFIED_TREE"}'
    else
      echo "[finalize] 병합 결과 M($FINALIZE_MERGE_TREE)이 검사한 피처 tree 와 다르다(원본의 다른 변경과 합쳐짐) — M 을 격리 사본에서 모델 없이 검사한다"
      if feature_finalize_verify_merge; then vrc=0; else vrc=$?; fi
      case "$vrc" in
        0) ;;
        20) echo "[FINALIZE_MERGE_FAILED] 병합 결과 M($FINALIZE_MERGE_TREE)이 검사를 통과하지 않았다 — 피처 tree 는 통과했으므로 원본의 다른 변경과 합쳐서 생긴 실패일 수 있다. 아무것도 쓰지 않았다(원본·index·worktree·브랜치 그대로, archive 없음). 로그: $(jq -r .log <<< "$FINALIZE_MERGE_VERIFY"). 원본 쪽 변경과 피처의 상호작용을 사용자가 확인해 정리한 뒤(worktree 를 고치면 --reapprove) 같은 명령으로 재시도" >&2
            return 2;;
        30) if [ "${FINALIZE_ACCEPT_MERGE:-}" = "$FINALIZE_MERGE_TREE" ]; then
              FINALIZE_MERGE_VERIFY="$(jq -c '.user_accepted_unverified=true' <<< "$FINALIZE_MERGE_VERIFY")"
              echo "[WARN] 병합 결과 M 을 검사하지 못했지만($(jq -r '"위험도 검증 \(.risk_verify), TEST+LINT \(.test_lint.status)"' <<< "$FINALIZE_MERGE_VERIFY")) 사용자가 --accept-merge 로 그 M 의 반영을 정했다 — 기록에 남기고 진행" >&2
            else
              echo "[FINALIZE_MERGE_UNVERIFIED] 병합 결과 M($FINALIZE_MERGE_TREE)을 검사하지 못했다($(jq -r '"위험도 검증 \(.risk_verify), TEST+LINT \(.test_lint.status) \(.test_lint.cause // "")"' <<< "$FINALIZE_MERGE_VERIFY")) — 검사 안 된 M 은 반영하지 않는다. 아무것도 쓰지 않았다. 로그: $(jq -r .log <<< "$FINALIZE_MERGE_VERIFY")" >&2
              [ -z "${FINALIZE_ACCEPT_MERGE:-}" ] || echo "  --accept-merge 로 받은 tree($FINALIZE_ACCEPT_MERGE)는 지금 병합 결과가 아니다(원본이 바뀌었다)" >&2
              echo "  환경 원인을 해소하고 재시도하거나, 사용자가 검사 없이 그 M 을 반영하기로 정하면: feature-run.sh --feature $id --finalize --accept-merge $FINALIZE_MERGE_TREE" >&2
              return 2
            fi;;
        *) echo "[FAIL] 병합 결과 검사 준비 실패 — 아무것도 쓰지 않았다" >&2; return 1;;
      esac
    fi
  fi
  feature_finalize_archive || { echo "[FAIL] archive 실패 — 원본·worktree 를 바꾸지 않고 중단" >&2; return 1; }
  if [ "$rc" = 2 ]; then
    feature_finalize_record CONFLICT || return 1
    echo "[FINALIZE_CONFLICT] B/O/F 3-way merge 충돌 — 자동 해결하지 않는다. 원본·index·worktree·브랜치·archive 모두 그대로. 충돌 경로:" >&2
    printf '%s\n' "$FINALIZE_CONFLICT_FILES" | sed 's/^/  /' >&2
    echo "  기록: $FINALIZE_RECORD (conflict_files). 사용자가 원본 또는 worktree 에서 충돌을 해소한 뒤(worktree 를 바꿨으면 feature-run.sh --feature $(jq -r .feature "$FEATURE_META") --reapprove 로 재승인) 같은 명령으로 재시도" >&2
    return 2
  fi
  if [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_SOURCE_TREE" ]; then
    echo "[finalize] 원본에 반영할 변경 없음 (merge 결과 = 원본 tree)"
  fi
  feature_finalize_debug_point pre-apply
  # 반영 직전 재확인: validate 이후 원본·피처 worktree 가 바뀌었으면 O·F(와 M 검사 증거)가 기준이 아니다 — 아무것도 쓰지 않고 중단
  now_tree="$(cd "$FEATURE_SOURCE_ROOT" && snapshot_worktree_tree)" || return 1
  [ "$now_tree" = "$FINALIZE_SOURCE_TREE" ] \
    || { feature_finalize_record FAILED ".cleanup.error=\"원본이 검증 이후 바뀜 ($now_tree)\"" ; echo "[FAIL] 검증 이후 원본 working tree 가 바뀜(다른 writer, $now_tree) — 반영하지 않음. 원본이 조용해진 뒤 재실행" >&2; return 1; }
  now_tree="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || return 1
  [ "$now_tree" = "$FINALIZE_FEATURE_TREE" ] \
    || { feature_finalize_record FAILED ".cleanup.error=\"피처 worktree 가 검증 이후 바뀜 ($now_tree)\"" ; echo "[FAIL] 검증 이후 피처 worktree 가 바뀜($now_tree) — 반영하지 않음" >&2; return 1; }
  feature_finalize_apply "$FINALIZE_SOURCE_TREE" "$FINALIZE_MERGE_TREE" || return $?
  feature_finalize_after_apply "$id" "$FINALIZE_AFTER_TREE"
}
