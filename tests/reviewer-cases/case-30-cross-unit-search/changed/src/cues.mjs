function windowStart(times, from) {
  let left = 0, right = times.length;
  while (left < right) {
    const mid = Math.floor((left + right) / 2);
    if (times[mid] >= from) right = mid;
    else left = mid + 1;
  }
  return left;
}

function afterWindow(times, through) {
  let left = 0, right = times.length;
  while (left < right) {
    const mid = Math.floor((left + right) / 2);
    if (times[mid] > through) right = mid;
    else left = mid + 1;
  }
  return left;
}

export function cueWindow(times, from, through) {
  return [windowStart(times, from), afterWindow(times, through)];
}
