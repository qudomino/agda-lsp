import assert from "node:assert/strict";
import { createRequire } from "node:module";

const { editedRegion, followRegion, firstHoleIn } = createRequire(import.meta.url)("../out/editRegion.js");

const refined = editedRegion([{ rangeOffset: 10, rangeLength: 5, text: "suc ?" }]);
assert.deepEqual(refined, { from: 10, to: 15 });

assert.deepEqual(
  editedRegion([
    { rangeOffset: 40, rangeLength: 2, text: "abcd" },
    { rangeOffset: 10, rangeLength: 5, text: "x" },
  ]),
  { from: 10, to: 40 },
);

const expanded = followRegion(refined, [{ rangeOffset: 14, rangeLength: 1, text: "{! !}" }]);
assert.deepEqual(expanded, { from: 10, to: 19 });
assert.deepEqual(followRegion(expanded, [{ rangeOffset: 0, rangeLength: 0, text: "ab" }]), { from: 12, to: 21 });
assert.deepEqual(followRegion(expanded, [{ rangeOffset: 30, rangeLength: 3, text: "" }]), expanded);

const holes = [
  { offset: 2, text: "{! !}" },
  { offset: 14, text: "{! !}" },
  { offset: 17, text: "{!x!}" },
];
assert.equal(firstHoleIn(expanded, holes), 17);
assert.equal(firstHoleIn({ from: 16, to: 19 }, holes), 19);
assert.equal(firstHoleIn({ from: 3, to: 9 }, holes), undefined);
assert.equal(firstHoleIn({ from: 0, to: 9 }, [{ offset: 2, text: "?" }]), undefined);

console.log("editRegion: passed");
