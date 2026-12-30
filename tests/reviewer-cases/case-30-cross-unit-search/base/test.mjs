import assert from "node:assert/strict";

const times = [0, 10, 10, 20];
if (process.argv[2] === "seek") {
  const { firstAtOrAfter } = await import("./src/timeline.mjs");
  assert.equal(firstAtOrAfter([], 0), 0);
  assert.equal(firstAtOrAfter(times, 10), 1);
  assert.equal(firstAtOrAfter(times, 21), 4);
} else {
  const { cueWindow } = await import("./src/cues.mjs");
  assert.deepEqual(cueWindow(times, 10, 10), [1, 3]);
  assert.deepEqual(cueWindow(times, 1, 9), [1, 1]);
  assert.deepEqual(cueWindow([], 0, 1), [0, 0]);
}
