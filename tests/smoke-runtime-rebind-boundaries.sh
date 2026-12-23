#!/usr/bin/env bash
# Runtime rebind boundaries: interrupted journals, abandoned requests, and fresh
# followup evidence. Real state helpers; no model, network, install or build.
# smoke-shards: resume | native | handoff
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/.claude/skills/feature/scripts"
source "$ROOT/tests/case-select.sh"
source "$S/lib/binding.sh"
source "$S/lib/manage/rebind.sh"
source "$S/worker-session.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/smoke-rebind-boundaries-XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$T/out" ] || cat "$T/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
_store_step() { :; }
_rebind_runners() { :; }
_runtime_artifact_sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
FEATURE_SKILL_DIR="$ROOT/.claude/skills/feature"
REBIND_FEATURE=f1; REBIND_ORIGIN="$T/origin"; REBIND_TREE="$T/tree"; REBIND_WORK="$REBIND_TREE/.agent-work"
WORK_DIR="$REBIND_WORK"; REBIND_RESUMED=1; REBIND_TMP="$T/tmp"
ID="$(printf '%064d' 1)"
setup() {
  rm -rf "$REBIND_TREE" "$REBIND_ORIGIN"; mkdir -p "$REBIND_WORK/units/01-core" "$REBIND_ORIGIN/.claude" "$REBIND_TMP"
  echo '{"runtime_id":"B"}' > "$REBIND_WORK/runtime.json"
  echo '{"status":"DONE"}' > "$REBIND_WORK/units/01-core/done.json"
  printf '%s\n' "$ID" > "$REBIND_ORIGIN/$REBIND_TOKEN"
  REBIND_JOURNAL="$REBIND_WORK/runtime-rebind/$ID/journal.json"
  mkdir -p "${REBIND_JOURNAL%/*}" "$REBIND_WORK/.runner.lock"
  _binding_authority_files "$REBIND_TREE" > "$T/files" || fail 'authority fixture'
  jq -n --arg id "$ID" --rawfile files "$T/files" --arg phase "$1" '
    {version:1,rebind_id:$id,bound:{runtime_id:"A"},target:{runtime_id:"B"},
    files:($files|split("\n")|map(select(.!="")|split("\t")|{path:.[0],sha256:.[1]})),
    steps:(["LOCKED","OLD_BINDING_KEPT","BINDING_SWITCHED","VERIFIED","OLD_RUNNERS_GONE","TOKEN_CONSUMED"] as $s | $s[:($s|index($phase))+1])}' > "$REBIND_JOURNAL"
  if [ "$1" = TOKEN_CONSUMED ]; then mv "$REBIND_ORIGIN/$REBIND_TOKEN" "${REBIND_JOURNAL%/*}/consumed.token"; fi
}
apply() { RC=0; (cd "$REBIND_TREE" && _rebind_steps) > "$T/out" 2>&1 || RC=$?; }
if smoke_case resume; then
  for phase in VERIFIED OLD_RUNNERS_GONE TOKEN_CONSUMED; do
    for changed in done pending binding; do
      setup "$phase"
      case "$changed" in
        done) echo changed >> "$REBIND_WORK/units/01-core/done.json";;
        pending) mkdir -p "$REBIND_WORK/native-agent"; echo '{"request_id":"later"}' > "$REBIND_WORK/native-agent/pending.json";;
        binding) echo '{"runtime_id":"A"}' > "$REBIND_WORK/runtime.json";;
      esac
      before="$(cat "$REBIND_JOURNAL")"
      apply
      [ "$RC" = 2 ] && [ "$(cat "$REBIND_JOURNAL")" = "$before" ] && [ -d "$REBIND_WORK/.runner.lock" ] || fail "$phase/$changed: changed record completed (rc=$RC)"
      case "$changed" in
        done) echo '{"status":"DONE"}' > "$REBIND_WORK/units/01-core/done.json";;
        pending) rm "$REBIND_WORK/native-agent/pending.json";;
        binding) echo '{"runtime_id":"B"}' > "$REBIND_WORK/runtime.json";;
      esac
      apply
      [ "$RC" = 0 ] && [ ! -e "$REBIND_WORK/.runner.lock" ] && jq -e '.steps|index("LOCK_RELEASED")!=null' "$REBIND_JOURNAL" >/dev/null || fail "$phase/$changed: unchanged resume not complete"
    done
  done
  # Crash after lock removal, before recording release: reacquire, check, release.
  setup TOKEN_CONSUMED; rmdir "$REBIND_WORK/.runner.lock"; apply
  [ "$RC" = 0 ] && [ ! -e "$REBIND_WORK/.runner.lock" ] || fail 'release-window resume'
  # OLD_RUNNERS_GONE is not permanent evidence either.
  setup OLD_RUNNERS_GONE; _rebind_runners() { echo 'runner still alive'; }; apply
  [ "$RC" = 2 ] && [ -d "$REBIND_WORK/.runner.lock" ] && [ -f "$REBIND_ORIGIN/$REBIND_TOKEN" ] || fail 'resumed old runner must hold'
  _rebind_runners() { :; }
  pass 'resumed VERIFIED/OLD_RUNNERS_GONE/TOKEN_CONSUMED recheck binding, DONE, pending and live runner; restored evidence resumes'
  smoke_case_done resume
fi
if smoke_case native; then
  setup VERIFIED; nd="$REBIND_WORK/native-agent"; mkdir -p "$nd/requests" "$nd/results"
  request() { jq -n --arg state "$1" --arg feature "${2:-f1}" --arg root "${3:-$REBIND_TREE}" \
    '{version:1,request_id:"rid",backend:"claude_native",state:"ABANDONED",abandoned_from_state:$state,feature_id:$feature,worktree_root:$root}' > "$nd/requests/rid.json"; }
  request DISPATCHED
  held="$(cd "$REBIND_TREE" && _rebind_work_holds)"; [ -n "$held" ] && grep -q rid <<< "$held" || fail 'discarded DISPATCHED lost hold'
  request DISPATCHING; [ -n "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'discarded DISPATCHING lost hold'
  request RESULT_READY; [ -n "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'RESULT_READY without capture accepted'
  echo '{"version":1,"request_id":"wrong","agent_id":"a"}' > "$nd/results/rid.capture.json"
  [ -n "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'wrong capture accepted'
  echo '{"version":1,"request_id":"rid","agent_id":"a"}' > "$nd/results/rid.capture.json"
  [ -z "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'terminal capture held'
  rm "$nd/results/rid.capture.json"; request PREPARED
  [ -z "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'unsent request held'
  request DISPATCHING; jq '.abandoned_dispatch_evidence={verdict:"DENIED"}' "$nd/requests/rid.json" > "$T/req"; mv "$T/req" "$nd/requests/rid.json"
  [ -z "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'denied request held'
  request DISPATCHED f2; [ -z "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'foreign feature held'
  mkdir "$T/other-tree"; request DISPATCHED f1 "$T/other-tree"
  [ -z "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'foreign worktree held'
  request DISPATCHED; echo broken > "$nd/requests/rid.json"
  [ -n "$(cd "$REBIND_TREE" && _rebind_work_holds)" ] || fail 'unreadable request ignored'
  pass 'discarded native: uncertain holds; captured/unsent/denied/foreign do not; malformed evidence holds'
  smoke_case_done native
fi
if smoke_case handoff; then
  setup VERIFIED
  cd "$REBIND_TREE" || exit 1
  git init -q; git config user.email smoke@test; git config user.name smoke
  echo '.agent-work/' > .gitignore; echo before > src.txt; git add .; git commit -qm fixture
  FEATURE_WORKER_SESSION=feature-worker; IMPL_CONTEXT_FILE="$WORK_DIR/implementation-context.json"
  DOC_GAP_RESUME="$WORK_DIR/doc-gap-resume.json"; CHECK_FIX_PENDING="$WORK_DIR/check-fix.json"
  snapshot_worktree_tree() { git add -A && git write-tree; }
  role_cli() { echo codex; }; role_backend() { echo codex_cli; }
  codex_session_ledger() { printf '%s/.session-%s.codex.json' "$WORK_DIR" "$1"; }
  unit_ids() { echo 01-core; }; unit_done_valid() { return 0; }
  worker_unit_done_tree() { cat "$WORK_DIR/proven.tree" 2>/dev/null; }
  verify_approved_fingerprint() { [ "$(cat "$WORK_DIR/approved.fingerprint")" = "$(snapshot_worktree_tree)" ]; }
  doc_gap_field() { jq -r "$1" "$DOC_GAP_RESUME"; }
  env_error() { echo "ERROR: $*" >&2; exit 1; }; stop_need_user() { echo "HOLD: $*" >&2; exit 2; }; log() { :; }
  seed_session() {
    rm -f "$WORK_DIR"/worker-session* "$WORK_DIR"/worker-handoff* "$WORK_DIR"/.session* "$WORK_DIR/proven.tree" "$DOC_GAP_RESUME" "$CHECK_FIX_PENDING"
    echo '{"generation":1,"session_bound":true,"contract_fingerprint":"old","last_completed_unit_id":"01-core"}' > "$WORK_DIR/worker-session.json"
    echo old-ledger > "$(codex_session_ledger "$FEATURE_WORKER_SESSION")"
    snapshot_worktree_tree > "$WORK_DIR/approved.fingerprint"
  }
  worker_contract_fingerprint() { echo new; }
  seed_session; echo test-mutated > src.txt
  before="$(cat "$WORK_DIR/worker-session.json")"; RC=0
  (NATIVE_WORKER_SITE=verify-fix; worker_session_rebind_rotate new) > "$T/out" 2>&1 || RC=$?
  [ "$RC" = 2 ] && [ "$(cat "$WORK_DIR/worker-session.json")" = "$before" ] && [ ! -e "$WORK_DIR/worker-handoff.json" ] && [ ! -e "$(codex_session_ledger "$FEATURE_WORKER_SESSION").gen1" ] || fail 'unapproved verify tree retired session'
  # Early boundary check must run even when ordinary telemetry rotation is off.
  RC=0; (_WORKER_REBIND_PENDING=1; WORKER_SESSION_ROTATE_INPUT_TOKENS=0; worker_rotation_followup_boundary verify-fix; echo called > "$T/call") > "$T/out" 2>&1 || RC=$?
  [ "$RC" = 2 ] && [ ! -e "$T/call" ] || fail 'disabled threshold bypassed rebind source check'
  for site in verify-fix check-fix review-gap; do
    seed_session; tree="$(snapshot_worktree_tree)"
    case "$site" in
      check-fix) echo "$tree" > "$WORK_DIR/proven.tree";;
      review-gap) jq -n --arg t "$tree" '{source_tree:$t}' > "$DOC_GAP_RESUME";;
    esac
    RC=0; (NATIVE_WORKER_SITE="$site"; worker_session_rebind_rotate new) > "$T/out" 2>&1 || RC=$?
    [ "$RC" = 0 ] && [ "$(jq -r .generation "$WORK_DIR/worker-session.json")" = 2 ] && [ -f "$(codex_session_ledger "$FEATURE_WORKER_SESSION").gen1" ] || fail "$site proven source rejected"
    jq -e --arg tree "$tree" --arg site "$site" '.source_tree==$tree and .next_site==$site and .version==2' "$WORK_DIR/worker-handoff.json" >/dev/null || fail "$site handoff wrong"
  done
  seed_session; NATIVE_WORKER_SITE=check-fix; RC=0
  (worker_session_rebind_rotate new) > "$T/out" 2>&1 || RC=$?
  [ "$RC" = 2 ] && [ ! -e "$WORK_DIR/worker-handoff.json" ] || fail 'unproven check-fix accepted'
  pass 'rebind followup uses existing source proof at all three sites, before ledger retirement; unproven tree cannot become approval'
  smoke_case_done handoff
fi
