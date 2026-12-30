export function firstAtOrAfter(times, target) {
  let low = 0, high = times.length;
  while (low < high) {
    const mid = Math.floor((low + high) / 2);
    if (times[mid] < target) low = mid + 1;
    else high = mid;
  }
  return low;
}
