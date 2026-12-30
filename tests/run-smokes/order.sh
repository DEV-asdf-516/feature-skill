#!/usr/bin/env bash
# 기존 소요 시간으로 작업 배정 순서를 정한다.

smoke_order_jobs() {
  # 오래 걸린 작업부터 넘긴다(기록 없는 새 작업은 맨 앞). 기록은 "<작업 ID>\t<초>\t<상태>" — 통과 시간이 있으면 그것을 쓴다.
  # 한 파일의 선택된 묶음 시간이 파일 한도에 닿으면 그 파일을 가장 긴 묶음 순위에 모은다.
  # 서로 떨어져 돌면 한도를 직렬로 소진한다. 동시 실행 구간은 종전과 같이 한 번만 센다.
  # 정렬이 실패하거나 결과가 작업 집합의 순열이 아니면 알리고 계획 순서(job_lines)로 돈다.
  TIMINGS="$ROOT/.agent-work/smoke-timings.tsv"
  if ! ordered="$(set -o pipefail; printf '%s\n' "$job_lines" | while IFS= read -r j; do printf '%s\t%s\n' "$(job_id "$j")" "$j"; done \
      | awk -F'\t' -v f="$TIMINGS" -v parallel="$JOBS" -v limit="$SMOKE_TIMEOUT_SEC" '
        BEGIN { while ((getline l < f) > 0) { split(l, a, "\t"); if (a[3] == "" || a[3] == "PASS" || !(a[1] in t)) t[a[1]] = a[2] } }
        {
          split($2, a, "[|]"); file[NR]=a[1]; job[NR]=$2
          sec[NR]=($1 in t ? t[$1]+0 : 999999)
          if ($1 in t) total[a[1]]+=sec[NR]
          if (sec[NR]>peak[a[1]]) peak[a[1]]=sec[NR]
        }
        END { for (i=1; i<=NR; i++) {
          name=file[i]
          print (parallel>1 && total[name]>=limit ? peak[name] : sec[i]) "\t" name "\t" sec[i] "\t" job[i]
        } }' | sort -t$'\t' -k1,1nr -k2,2 -k3,3nr | cut -f4)" \
    || ! printf '%s\n' "$job_lines" | ORDERED="$ordered" awk 'BEGIN { n = split(ENVIRON["ORDERED"], o, "\n"); for (i = 1; i <= n; i++) c[o[i]]++ }
        { c[$0]-- } END { for (k in c) if (c[k] != 0) exit 1 }'; then
    echo "[run-smokes] 실행 순서를 정하지 못했다(정렬 실패 또는 작업 집합과 다름) — 계획 순서로 돈다" >&2
    ordered="$job_lines"
  fi
}
