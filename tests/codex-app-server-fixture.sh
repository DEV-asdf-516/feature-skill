#!/usr/bin/env bash
# =============================================================
# Codex App Server backend 스모크의 공용 준비 — 임시 저장소·가짜 App Server·런타임 사본·호출과 기록 조회 도우미
# 파일 경로: tests/codex-app-server-fixture.sh
# tests/smoke-codex-app-server.sh · smoke-codex-app-server-gates.sh · smoke-codex-app-server-lifecycle.sh 가 source 한다. 직접 실행하지 않는다.
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-appserver-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/side" "$TMP/state"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
command -v node >/dev/null 2>&1 || fail "node 가 없다 — 이 스모크의 가짜 App Server(tests/fake-codex-app-server.mjs)는 Node.js 18+ 로 돈다(런타임은 Rust 실행 파일이다)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"   # run-smokes 가 스테이징한 Rust 런타임 — 스킬 사본의 bin/ 으로 복사한다(I2 의 프로젝트 사본은 tests/embedded-install.sh 가 만든다)
unset CODEX_APP_GUARD_REVIEWED_SHA256   # 사용자 환경에 등록된 가드 지문이 사례(배포본 지문 하나만 통과)를 흐리지 않게 한다

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
runtime_artifact_copy "$FEATURE_SMOKE_RUNTIME_DIR" "$TMP/repo/.claude/skills/feature/bin" || fail "런타임 복사 실패: $RUNTIME_ARTIFACT_DETAIL"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
# 새 설치의 기본값을 검증한다 — CODEX_BACKEND 줄은 건드리지 않는다(소스 config.sh 의 기본값이 app_server 여야 한다).
grep -q '^CODEX_BACKEND="app_server"' "$CFG" || fail "소스 config.sh 의 CODEX_BACKEND 기본값이 app_server 가 아니다"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
# 역할 CLI 고정: 이 스모크는 Codex 어댑터 규약을 검증한다 — production config 의 모델→CLI 매핑이 바뀌어도 사례 의미가 유지된다.
sed -i.bak 's/^REVIEWER_CLI=.*/REVIEWER_CLI="codex"/; s/^VALIDATOR_CLI=.*/VALIDATOR_CLI="codex"/; s/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^DESIGNER_CLI=.*/DESIGNER_CLI="claude"/; s/^WORKER_CLI=.*/WORKER_CLI="codex"/; s/^WORKER_MODEL=.*/WORKER_MODEL="gpt-6-luna"/; s/^REVIEWER_MODEL=.*/REVIEWER_MODEL="gpt-5.6-sol"/' "$CFG" && rm -f "$CFG.bak"
cd "$TMP/repo" || exit 1
ROOT="$(pwd)"   # config.sh 의 PROJECT_ROOT 와 같은 표기(TMPDIR 끝의 / 로 생기는 // 없음)
git init -q
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
# 편집 역할의 필수 훅 게이트: 훅이 부를 스크립트가 작업 루트에 있어야 한다(등록·활성·신뢰 상태는 가짜 서버의 hooks/list 가 돌려준다).
mkdir -p .codex/hooks && cp "$PROJECT_SRC/.codex/hooks/worker_guard.sh" .codex/hooks/worker_guard.sh   # 실제 가드를 쓴다 — 게이트가 선언이 아니라 본문의 지문을 배포본과 대조한다
printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"bash .codex/hooks/worker_guard.sh"}]}]}}\n' > .codex/hooks.json
mkdir -p src && echo "base 01" > src/u01.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
# 계약 정본: 공용 fixture 의 1-unit IMPL 계약. 루프만 도므로 projection(feature-scope.json)은 러너 대신 정본에서 만든다
source "$PROJECT_SRC/tests/contract-fixture.sh"
printf '{"feature":"smoke-appserver"}\n' > .agent-work/feature.json
export CONTRACT_FEATURE_ID=smoke-appserver
contract_fixture_impl "$TMP/repo" smoke-appserver "01-intake:src/u01.txt:tests/u01-test.sh" && contract_fixture_accept "$TMP/repo" smoke-appserver 1 \
  && ( source "$LOADER" && contract_project .agent-work ) > /dev/null || fail "픽스처: 계약 정본 수용·projection 실패"
mkdir -p "$TMP/seed" && cp .agent-work/feature-contract.json .agent-work/contract-state.json "$TMP/seed/"
contract_seed() { # 테스트 환경 정리 — 정본·state 를 시드로, 원장(수정자·디자이너 판정)과 디자이너 candidate·disposition 을 지운다
  cp "$TMP/seed/feature-contract.json" "$TMP/seed/contract-state.json" .agent-work/
  rm -f .agent-work/decisions.jsonl .agent-work/reviews/designer-*design-round-*
}
# 편집 역할의 판정·수정 흉내(셸 명령 문자열 — FAKE_EDIT_CMD 나 edit-<n>.sh 로 실행된다)
fix_disp() { # NN → 그 attempt Round 1 수정자 판정 파일에 R-01 ACCEPT 를 더하는 명령
  printf 'printf "%%s\\n" "{\\"issue_id\\":\\"R-01\\",\\"disposition\\":\\"ACCEPT\\",\\"reason\\":\\"src/u01.txt:L2\\"}" >> .agent-work/reviews/impl-attempt-%s/fixer-dispositions-round-01.jsonl' "$1"
}
DESIGNER_EDIT='c="$(ls -t .agent-work/reviews/designer-candidate-*.toon | head -1)"; sed "s/\(statement: Unit 01-intake.*\)$/\1 revised by designer/" "$c" > "$c.tmp" && mv "$c.tmp" "$c"; printf "%s\n" "{\"issue_id\":\"B-01\",\"disposition\":\"ACCEPT\",\"reason\":\"fixed\"}" >> "$(printf "%s" "$c" | sed "s/designer-candidate-/designer-dispositions-/; s/\.toon$/.jsonl/")"'
REVIEW_LOOP=".claude/skills/feature/scripts/impl-review-loop.sh"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
SCHEMA=".claude/skills/feature/schemas/impl-review.schema.json"
WORKER_SCHEMA_FILE=".claude/skills/feature/schemas/worker-result.schema.json"
export FAKE_LOG="$TMP/calls.log" FAKE_STATE="$TMP/state" MOCK_LOG="$TMP/calls.log" FEATURE_LIVE_TEE=1
: > "$FAKE_LOG"

# --- 가짜 codex: 독립 프로세스 가짜 App Server(프로토콜을 실제로 주고받는다). exec 가 불리면 "EXEC ..." 를 남기고 실패한다 ---
printf '#!/usr/bin/env bash\nexec node "%s" "$@"\n' "$PROJECT_SRC/tests/fake-codex-app-server.mjs" > "$TMP/bin/codex"
# --- 가짜 claude (수정자 전용) ---
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude editor" >> "$MOCK_LOG"
eval "${FAKE_EDIT_CMD:-true}"
printf '{"type":"result","result":"ok","session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}\n'
EOF
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"

turns() { grep -c '^rpc turn/start ' "$FAKE_LOG" || true; }
spawns() { grep -c '^spawn ' "$FAKE_LOG" || true; }
execs() { grep -c '^EXEC ' "$FAKE_LOG" || true; }
reset_case() {
  : > "$FAKE_LOG"; rm -rf "$FAKE_STATE"; mkdir -p "$FAKE_STATE"; printf '{"ok":true}' > "$FAKE_STATE/reply-default.txt"
  rm -rf .agent-work/.session-* .agent-work/usage.jsonl .agent-work/cli-anomalies.jsonl .agent-work/codex-app-server "$TMP/side"; mkdir -p "$TMP/side"
}
ro_call() { # key out [prompt]
  ( set -e; source "$LOADER"; run_readonly_json_role REVIEWER "$1" "smoke-$1" "$SCHEMA" "$2" "${3:-prompt}" "" )
}
edit_call() { # ROLE key raw [schema out] → run_edit_role 의 반환값
  ( source "$LOADER"; run_edit_role "$1" "$2" "smoke-$2" "$3" "prompt" "" "${4:-}" "${5:-}" )
}
accept() { ( set -e; source "$LOADER"; role_session_accept "$1" "$2" "smoke-accept" ); }
rec() { printf '.agent-work/.session-%s.codex-turn.json' "$1"; }
state_of() { jq -r '.state' "$(rec "$1")"; }
code_of() { jq -r '.outcome.code // ""' "$(rec "$1")"; }
cli() { bash .claude/skills/feature/scripts/codex-app-server.sh "$@"; }
expect_fail() { # 사례이름 로그파일 기대문자열... (직전 명령이 실패했어야 한다 — 호출부가 && fail 로 확인)
  local name="$1" logf="$2"; shift 2
  local s; for s in "$@"; do grep -q -- "$s" "$logf" || { cat "$logf"; fail "$name: 로그에 '$s' 없음"; }; done
}

# Rust 런타임 실행 파일 바꿔치기(G3·V1) — 스킬 사본의 bin/ 만 바꾸고 사례 끝에 되돌린다. 스텁은 --runtime-info 만 주어진 JSON 으로 답하고 나머지 명령은 원래 실행 파일로 넘긴다.
RTBIN=".claude/skills/feature/bin"
cp "$RTBIN/feature-codex-app-server" "$TMP/rt-fcas.real" && cp "$RTBIN/runtime-manifest.json" "$TMP/rt-manifest.keep" || fail "런타임 보관 실패"
rt_info() { "$TMP/rt-fcas.real" --runtime-info; }
rt_sha() { ( source "$LOADER"; sha256_stdin < "$RTBIN/feature-codex-app-server" ); }
rt_stub() { # runtime-info JSON — 스텁을 쓰고 manifest 의 SHA-256·크기를 스텁에 맞춘다(실행 파일 검증은 통과한다)
  { printf '#!/usr/bin/env bash\n'; printf '[ "$1" != --runtime-info ] || { printf "%%s\\n" %q; exit 0; }\n' "$1"; printf 'exec %q "$@"\n' "$TMP/rt-fcas.real"; } > "$RTBIN/feature-codex-app-server"
  chmod +x "$RTBIN/feature-codex-app-server"
  jq --arg s "$(rt_sha)" --argjson n "$(wc -c < "$RTBIN/feature-codex-app-server" | tr -d ' ')" '.binaries["feature-codex-app-server"] |= (.sha256 = $s | .size = $n)' "$TMP/rt-manifest.keep" > "$RTBIN/runtime-manifest.json"
}
rt_restore() { cp "$TMP/rt-fcas.real" "$RTBIN/feature-codex-app-server" && cp "$TMP/rt-manifest.keep" "$RTBIN/runtime-manifest.json" || fail "런타임 복원 실패"; }

PREFLIGHT_CACHE=".agent-work/.codex-app-server-preflight.json"
