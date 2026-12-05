import assert from "node:assert/strict";
import { createRequire } from "node:module";

const { Lifecycle } = createRequire(import.meta.url)("../out/lifecycle.js");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const lifecycle = new Lifecycle();
const events = [];
let running = 0;
const step = (name) => async () => {
  running++;
  assert.equal(running, 1, "tasks do not overlap");
  events.push(`${name} begins`);
  await sleep(20);
  events.push(`${name} ends`);
  running--;
};
const restart = lifecycle.coalesced(step("restart"));
lifecycle.chain(step("start"));
restart();
restart();
restart();
await lifecycle.chain(async () => {});
assert.deepEqual(events, ["start begins", "start ends", "restart begins", "restart ends"], "restarts asked for while one waits run once, after the start");
events.length = 0;
const failing = lifecycle.chain(async () => {
  throw new Error("no server");
});
await failing;
await restart();
assert.deepEqual(events, ["restart begins", "restart ends"], "a failed task does not stop the ones after it");
console.log("lifecycle: passed");
