import assert from "node:assert/strict";
import fs from "node:fs";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const textmate = require("vscode-textmate");
const oniguruma = require("vscode-oniguruma");
await oniguruma.loadWASM(fs.readFileSync(require.resolve("vscode-oniguruma/release/onig.wasm")).buffer);

const pkg = JSON.parse(fs.readFileSync(new URL("../package.json", import.meta.url)));
const files = Object.fromEntries(pkg.contributes.grammars.map((g) => [g.scopeName, new URL(`../${g.path}`, import.meta.url)]));
const registry = new textmate.Registry({
  onigLib: Promise.resolve({ createOnigScanner: (s) => new oniguruma.OnigScanner(s), createOnigString: (s) => new oniguruma.OnigString(s) }),
  loadGrammar: async (scope) => (files[scope] ? textmate.parseRawGrammar(fs.readFileSync(files[scope], "utf8"), files[scope].pathname) : null),
});

const samples = {
  "text.agda.markdown": "The data here is prose.\n\n```agda\ndata D : Set where\n```\n",
  "text.agda.latex": "The data here is prose.\n\\begin{code}\ndata D : Set where\n\\end{code}\n",
  "text.agda.rst": "The data here is prose::\n\n  data D : Set where\n\nMore prose.\n",
  "text.agda.org": "The data here is prose.\n#+BEGIN_SRC agda2\ndata D : Set where\n#+end_src\n",
  "text.agda.typst": "The data here is prose.\n```agda\ndata D : Set where\n```\n",
  "text.agda.forester": "The data here is prose.\n\\agda{\ndata D : Set where\n}\n",
};

for (const [scope, text] of Object.entries(samples)) {
  const grammar = await registry.loadGrammar(scope);
  assert.ok(grammar, scope);
  let state = textmate.INITIAL;
  const keywordScopes = [];
  for (const line of text.split("\n")) {
    const { tokens, ruleStack } = grammar.tokenizeLine(line, state);
    state = ruleStack;
    const at = line.indexOf("data");
    if (at >= 0) keywordScopes.push(tokens.find((t) => t.startIndex <= at && at < t.endIndex).scopes);
  }
  assert.equal(keywordScopes.length, 2, `${scope}: both occurrences of data are found`);
  assert.ok(!keywordScopes[0].includes("keyword.other.agda"), `${scope}: prose is not Agda: ${keywordScopes[0]}`);
  assert.ok(keywordScopes[1].includes("keyword.other.agda"), `${scope}: the code block is Agda: ${keywordScopes[1]}`);
}
console.log("grammar: passed");
