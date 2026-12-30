#!/usr/bin/env bash
# 계획 대비 실제 실행 결과를 집계한다.

# 중첩 실행도 자기 빈 홈과 no-store 를 쓴다. 평소에는 보호 경로가 모두 없으므로
# 대규모 설치본의 목록과 해시를 훑지 않고, 쓰기 흔적(깨진 링크 포함)의 유무만 본다.
home_writes() {
  local path
  for path in "$HOME/.local/share/feature-skill" "$HOME/.claude/skills/feature" \
      "$HOME/.claude/skills/feature-patch" "$HOME/.local/bin/feature-skill" "$LOGS/no-store/feature-skill"; do
    if [ -e "$path" ] || [ -L "$path" ]; then printf '%s\n' "$path"; fi
  done
}

# 시간 기록: "<작업 ID>\t<초>\t<상태>". 통과 시간은 덮어쓰고, 실패·중단 시간은 통과 기록이 없을 때만 남긴다. 동시 실행끼리 잠금 뒤 합친다
mkdir -p "$(dirname "$TIMINGS")" && if lock_dir "$TIMINGS.lock"; then
  tmp_timings="$(mktemp "$TIMINGS.XXXXXX")"
  { [ ! -f "$TIMINGS" ] || cat "$TIMINGS"; awk '$1 != "SKIP" { s = ($1 == "PASS") ? "PASS" : "FAIL"; sub(/s$/, "", $3); print $2 "\t" $3 "\t" s }' "$LOGS/jobs.txt"; } \
    | awk -F'\t' '{ st = ($3 == "") ? "PASS" : $3; if (st == "PASS" || !($1 in t) || s[$1] != "PASS") { t[$1] = $2; s[$1] = st } } END { for (k in t) print k "\t" t[k] "\t" s[k] }' \
    > "$tmp_timings" && mv "$tmp_timings" "$TIMINGS"
  rm -f "$tmp_timings"; rmdir "$TIMINGS.lock"
fi
# 집계: 기대 집합은 계획의 작업 집합(job_lines)이다 — 실행 순서 목록이 아니다. 각 계산은 명령 하나로 하고 그 종료 코드를 본다.
# 집계 계산이 실패하면(agg_err) 결과를 확정하지 않는다 — 125(시간 초과가 확인됐으면 124)
agg_err=""
fails="$(grep -c '^FAIL ' "$LOGS/summary.txt")"; [ "$?" -le 1 ] || agg_err+=" summary.txt"
passes="$(grep -c '^PASS ' "$LOGS/summary.txt")"; [ "$?" -le 1 ] || agg_err+=" summary.txt"
job_fails="$(grep -c '^FAIL ' "$LOGS/jobs.txt")"; [ "$?" -le 1 ] || agg_err+=" jobs.txt"
skipped="$(awk '$1=="SKIP" {print $2}' "$LOGS/jobs.txt")" || agg_err+=" skipped"
if [ -n "$skipped" ]; then
  [ "$FAIL_FAST" = 1 ] && [ "$job_fails" -gt 0 ] || agg_err+=" unexpected-skip"
  echo "실패 뒤 미실행 작업 $(printf '%s\n' "$skipped" | grep -c .)개 (SKIP) — 다음 실행에서 다시 검사한다"
fi
inconclusive="$(grep -c ' INCONCLUSIVE(' "$LOGS/jobs.txt")"; [ "$?" -le 1 ] || agg_err+=" jobs.txt"
# 시간 초과는 작업 ID(basename)로 합쳐 한 번씩 센다: 감시자·실행기가 남긴 표식(결과 줄이 쓰이기 전에 run_one 이 죽어도 남는다) ∪ 작업 결과 줄의 TIMEOUT(표식을 못 써도 남는다)
timeout_ids="$(set -o pipefail; { find "$LOGS" -maxdepth 1 -name '*.timeout'; s1=$?; awk '/ TIMEOUT\(/ { print $2 }' "$LOGS/jobs.txt"; s2=$?; [ "$s1$s2" = 00 ]; } \
  | awk '{ n = split($0, p, "/"); sub(/\.timeout$/, "", p[n]); if (!seen[p[n]]++) print p[n] }')" || agg_err+=" timeout"
timeouts=0; while IFS= read -r x; do [ -z "$x" ] || timeouts=$((timeouts + 1)); done <<< "$timeout_ids"
all_ids=""; units=""
# 결과 단위(파일 전체, 묶음이 다 고른 파일은 그 파일, 일부만 고른 묶음은 그 묶음)마다 summary.txt 에도 결과 줄이 있어야 한다 — 작업 줄이 다 있어도
# 파일 집계 줄이 빠졌으면(집계 잠금 실패 등) 그 결과는 확정되지 않았다
while IFS= read -r j; do
  all_ids+="$(job_id "$j")"$'\n'
  u="${j%%|*}"
  [ -z "${j#*|}" ] || case $'\n'"$complete_files"$'\n' in *$'\n'"$u"$'\n'*) ;; *) u="$(job_id "$j")";; esac
  case $'\n'"$units" in *$'\n'"$u"$'\n'*) ;; *) units+="$u"$'\n';; esac
done <<< "$job_lines"
missing="$(printf '%s' "$all_ids" | awk -v f="$LOGS/jobs.txt" 'BEGIN { while ((r = (getline l < f)) > 0) { split(l, a, " "); seen[a[2]] = 1 }; if (r < 0) exit 2 } NF && !($0 in seen)')" || agg_err+=" jobs.txt"
unit_missing="$(printf '%s' "$units" | awk -v f="$LOGS/summary.txt" 'BEGIN { while ((r = (getline l < f)) > 0) { split(l, a, " "); seen[a[2]] = 1 }; if (r < 0) exit 2 } NF && !($0 in seen)')" || agg_err+=" summary.txt"
missing="$(printf '%s\n%s\n' "$missing" "$unit_missing" | awk 'NF && !seen[$0]++')" || agg_err+=" missing"
dups="$(awk '{ if (c[$2]++ == 1) print $2 }' "$LOGS/jobs.txt")" || agg_err+=" jobs.txt"
wall="$(awk -v a="$RUN_MONO0" -v b="$(mono)" 'BEGIN { printf "%.1f", b - a }')"
echo "----"
[ -z "$missing" ] || printf 'MISSING %s\n' $missing
[ -z "$dups" ] || printf 'DUPLICATE %s\n' $dups
[ -z "$agg_err" ] || echo "[run-smokes] 결과를 집계하지 못했다(${agg_err# }) — 결과를 확정하지 않는다" >&2
echo "통과 $passes / 실패 $fails / $(( $(date +%s) - start ))s / TIMEOUT $timeouts / INCONCLUSIVE $inconclusive / MISSING $(printf '%s' "$missing" | grep -c .)"
if [ "$fails" != 0 ] || [ "$job_fails" != 0 ]; then
  grep '^FAIL ' "$LOGS/jobs.txt" | while read -r _ id _ extra; do
    lg="$LOGS/$(basename "$id").log"
    if [ -n "$extra" ]; then
      echo "===== $id $extra — 로그: $lg (끝 20줄) ====="
    else
      echo "===== $id (끝 20줄) ====="
    fi
    tail -20 "$lg"
    # 끝 20줄에 원인이 밀려나는 일이 잦다(실패 뒤에 러너 출력 꼬리를 붙이는 스모크) — 첫 실패 표시를 따로 보인다
    first="$(grep -m 2 -E '^\[SMOKE FAIL\]|^FAIL: |^\[FAIL\]' "$lg" 2>/dev/null | cut -c1-300)"
    [ -z "$first" ] || printf '%s\n' "$first" | sed 's/^/  첫 실패 표시: /'
    case "$id" in
      *@*) first_case="${id##*@}"; echo "  재현: bash tests/run-smokes.sh --strict-selectors ${id%@*}:${first_case%%+*}";;
      *) echo "  재현: bash tests/run-smokes.sh --strict-selectors $id";;
    esac
  done
fi
# 시간 초과가 하나라도 있으면 종료 코드는 124 다 — 같은 실행의 일반 실패가 그 뒤에 묻히지 않게 종류별로 한 줄에 모은다
awk '/^FAIL / { k = "일반 실패"; if ($0 ~ / TIMEOUT\(/) k = "시간 초과"; else if ($0 ~ / INCONCLUSIVE\(/) k = "결과 불명"; v[k] = v[k] " " $2; any = 1 }
  END { if (any) { printf "실패 종류:"; for (i = split("일반 실패|시간 초과|결과 불명", o, "|"); i > 0; i--) if (o[i] in v) printf " [%s]%s", o[i], v[o[i]]; print "" } }' "$LOGS/jobs.txt"
home_changed="$(home_writes)"
[ -z "$home_changed" ] || { echo "[FAIL] 스모크가 격리 홈의 보호된 공용 런타임 위치에 썼다:"; printf '%s\n' "$home_changed" | sed 's/^/  /'; } >&2
exit_code=0
if [ "$timeouts" != 0 ]; then exit_code=124
elif [ -n "$agg_err" ] || [ -n "$missing" ] || [ -n "$dups" ] || [ "$inconclusive" != 0 ]; then exit_code=125
elif [ "$fails" != 0 ] || [ "$job_fails" != 0 ] || [ -n "$home_changed" ]; then exit_code=1; fi
# 실행 결과를 JSON 으로 남긴다(작업별 시작·끝·CPU·로그, 최대 동시 작업 수, cargo 단계 시간)
jq -R -s --arg plan "$LOGS/plan.json" --arg wall "$wall" --argjson rc "$exit_code" --arg missing "$missing" --arg cargo "$(cat "$LOGS/cargo.tsv")" --arg mono0 "$RUN_MONO0" \
  --arg skipped "$skipped" --argjson fast "$FAIL_FAST" '
  (split("\n") | map(select(. != "") | split("\t") | {id:.[0], file:.[1], cases:(.[2] | split("+") | map(select(. != ""))),
     start:((.[3] | tonumber) - ($mono0 | tonumber)), end:((.[4] | tonumber) - ($mono0 | tonumber)), exit:(.[5] | tonumber), result:.[6],
     user_cpu_sec:(.[7] | tonumber), sys_cpu_sec:(.[8] | tonumber), log:.[9], limit_sec:(.[10] // "" | if . == "" then null else tonumber end)}
     | .sec = (.end - .start))) as $jobs
  | {caller:($ENV.FEATURE_TEST_RUN // null), wall_sec:($wall | tonumber), exit_code:$rc, plan:$plan,
     cargo:($cargo | split("\n") | map(select(. != "") | split("\t") | {step:.[0], sec:(.[1] | tonumber)})),
     missing:($missing | split("\n") | map(select(. != ""))), fail_fast:($fast==1), skipped:($skipped | split("\n") | map(select(. != ""))),
     max_concurrent:([$jobs[] | [.start, 1], [.end, -1]] | sort | reduce .[] as $e ({n:0, m:0}; .n += $e[1] | .m = ([.m, .n] | max)) | .m),
     job_sec_total:([$jobs[].sec] | add // 0), cpu_sec_total:([$jobs[] | .user_cpu_sec + .sys_cpu_sec] | add // 0),
     longest:([$jobs[]] | sort_by(-.sec) | .[0:5] | map({id, sec})), jobs:$jobs}' "$LOGS/jobs.detail.tsv" > "$LOGS/run.json" 2>/dev/null \
  && echo "기록: $LOGS/run.json (계획 $LOGS/plan.json)" || echo "[run-smokes] run.json 을 쓰지 못했다(jq)" >&2
# 작업 시간 린트: 위반은 통과(0)만 실패(1)로 바꾸고, 판정 불가는 시간 초과(124)가 아니면 125 다. 바뀐 종료 코드는 run.json 에도 적는다
if [ -f "$LINT" ]; then
  final_code="$exit_code"
  bash "$LINT" --times "$LOGS/run.json"; lint_rc=$?
  if [ "$lint_rc" = 1 ]; then [ "$exit_code" != 0 ] || final_code=1
  elif [ "$lint_rc" != 0 ] && [ "$exit_code" != 124 ]; then final_code=125; fi
  if [ "$final_code" != "$exit_code" ]; then
    exit_code="$final_code"
    [ ! -f "$LOGS/run.json" ] || { jq --argjson rc "$exit_code" '.exit_code = $rc' "$LOGS/run.json" > "$LOGS/run.json.tmp" && mv "$LOGS/run.json.tmp" "$LOGS/run.json"; } \
      || echo "[run-smokes] run.json 의 종료 코드를 고치지 못했다(jq)" >&2
  fi
fi
exit "$exit_code"
