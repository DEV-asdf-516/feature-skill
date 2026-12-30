import assert from "node:assert/strict";
import { show } from "./src/controller.mts";

assert.equal(show({ title: "Run", events: ["miss", "hit", "miss"] }), "Run (2)");
assert.equal(show({ title: "", events: [] }), " (0)");
assert.equal(show({ events: [] }), "Unavailable");
