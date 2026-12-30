export function cueWindow(times, from, through) {
  let start = 0, end = times.length;
  while (start < times.length && times[start] < from) start++;
  while (end > 0 && times[end - 1] > through) end--;
  return [start, end];
}
