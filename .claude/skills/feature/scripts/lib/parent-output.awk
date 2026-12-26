# Keep one complete normal handoff for the Claude parent. The runner feeds
# this view only after tee has saved the full live log. Unknown states,
# diagnostics, duplicate/missing frames and large streams stay verbatim.
function flush_full(  i) {
  for (i = 1; i <= n; i++) print lines[i]
  n = 0
  full = 1
}
full { print; next }
{
  lines[++n] = $0
  bytes += length($0) + 1
  if (bytes > 65536 || /\[(WARN|ERROR|FAIL|STOP|주의)\]|[Pp]ermission denied|권한 거부|NATIVE_RESULT_REJECTED|NATIVE_ORIGIN_CHANGED/) {
    flush_full()
    next
  }
}
/^\[FEATURE-RESULT v1\]/ {
  starts++
  start = n
  docs = ($0 ~ /^\[FEATURE-RESULT v1\] exit=3 status=NEED_DOCS reason=(DESIGN_MISSING|IMPL_DOCS_MISSING)$/)
  agent = ($0 == "[FEATURE-RESULT v1] exit=42 status=NATIVE_AGENT_REQUIRED reason=PREPARED")
}
/^\[\/FEATURE-RESULT v1\]$/ { stops++; last = n }
/^  \[SKILL REFERENCE\]/ && start { refs++ }
/^[[:space:]]*FEATURE-NATIVE-DISPATCH / {
  line = $0
  sub(/^[[:space:]]*/, "", line)
  if (dispatch != "" && line != dispatch) flush_full()
  dispatch = line
  if (start) dispatch_in++
}
/\[CONTINUATION\] (STARTED|REUSED) / { armed = 1 }
END {
  if (full) exit
  if (starts != 1 || stops != 1 || last != n || refs != 1 ||
      !(docs && dispatch == "" || agent && armed && dispatch_in == 1)) {
    flush_full()
    exit
  }
  for (i = start; i <= last; i++) print lines[i]
}
