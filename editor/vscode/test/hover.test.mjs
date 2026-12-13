import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { codeHtml, rowsHtml } = require("../out/hoverHtml.js");
const MarkdownIt = require("markdown-it");
const md = new MarkdownIt({ html: true });

const rendered = md.renderInline(codeHtml([{ text: "_+_", type: "function" }, { text: " : " }, { text: "A * B", type: "type" }, { text: "\n[x] `y` <z>" }], { function: { colour: "#112233" }, type: { colour: "#445566", italic: true } }));
const text = rendered.replace(/<[^>]+>/g, "").replace(/&lt;/g, "<").replace(/&gt;/g, ">");
assert.equal(text, "_+_ : A * B[x] `y` <z>", "the code's text is shown as it is");
assert.match(rendered, /<span style="color:#112233;">_\+_<\/span>/, "segments keep their colour");
assert.match(rendered, /<i><span style="color:#445566;">A \* B<\/span><\/i>/, "and their font style");
assert.match(rendered, /<br>/, "line breaks are kept");
const linked = md.renderInline(codeHtml([{ text: "ℕ", type: "type", definition: { file: "/x/Nat.agda", offset: 24, module: "Nat" } }, { text: " → " }], {}, (d) => `command:open?${encodeURIComponent(JSON.stringify([d]))}`));
assert.match(linked, /<a href="command:open\?[^"]*Nat\.agda[^"]*" title="Go to definition">ℕ<\/a> → /, "a name with a definition is a link to it");
const table = md.render(`${rowsHtml([[[{ text: "x" }], [{ text: ":" }], [{ text: "ℕ", type: "type", definition: { file: "/x/Nat.agda", offset: 24, module: "Nat" } }]], [[{ text: "longer" }], [{ text: ":" }], [{ text: "A\n  → B" }]]], {}, (d) => `command:open?${encodeURIComponent(JSON.stringify([d]))}`)}\n\n`);
assert.match(table, /^<table><tr><td><code>x<\/code><\/td><td><code>:<\/code><\/td>/, "a context is a table with a row for each entry and a cell for each column");
assert.match(table, /<a href="command:open\?[^"]*Nat\.agda[^"]*" title="Go to definition">ℕ<\/a>/, "names in its cells link to their definition");
assert.match(table, /A<br>&nbsp;&nbsp;→ B/, "the later lines of a cell keep their indentation");
console.log("hover: passed");
