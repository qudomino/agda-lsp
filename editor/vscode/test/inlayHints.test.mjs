import assert from "node:assert/strict";
import { createRequire } from "node:module";

const { shortenGoalType } = createRequire(import.meta.url)("../out/inlayHints.js");
const hint = (type) => ({ label: [{ value: "?0" }, { value: ` : ${type}` }] });
const shown = (h) => h.label.map((p) => p.value).join("");

assert.equal(shown(shortenGoalType(hint("ℕ → ℕ"), 60)), "?0 : ℕ → ℕ", "a short type is shown whole");
assert.equal(shown(shortenGoalType(hint("𝔸𝔹ℂ𝔻𝔼"), 3)), "?0 : 𝔸𝔹…", "a long type is cut at characters, not UTF-16 units");
assert.equal(shown(shortenGoalType(hint("ℕ"), 0)), "?0", "0 shows only the number");
assert.equal(shown(shortenGoalType({ label: [{ value: "?1" }] }, 5)), "?1", "a goal without a type keeps its number");
console.log("inlay hints: passed");
