const vscode = require("vscode");
const assert = require("node:assert/strict");
const path = require("node:path");

const workspace = process.env.AGDA_LSP_WORKSPACE;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFor(what, f, timeout = 30000) {
  const end = Date.now() + timeout;
  let last;
  while (Date.now() < end) {
    try {
      last = await f();
      if (last) return last;
    } catch (e) {
      last = e;
    }
    await sleep(200);
  }
  throw new Error(`timed out waiting for ${what}: ${last instanceof Error ? last.message : JSON.stringify(last)}`);
}

function positionOf(document, needle, extra = 0) {
  const index = document.getText().indexOf(needle);
  assert.ok(index >= 0, `${needle} in ${document.fileName}`);
  return document.positionAt(index + extra);
}

async function hoverMarkup(document, position) {
  const hovers = await vscode.commands.executeCommand("vscode.executeHoverProvider", document.uri, position);
  return hovers.flatMap((h) => h.contents.map((c) => (typeof c === "string" ? c : c.value))).join("\n");
}

const shownText = (markup) => markup.replace(/\[(.*?)\]\(command:\S* "Go to definition"\)/g, "$1").replace(/<br>/g, "\n").replace(/<[^>]+>/g, "").replace(/\\(.)/g, "$1").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");

async function hoverText(document, position) {
  return shownText(await hoverMarkup(document, position));
}

const segmentText = (segments) => segments.map((s) => (s.table ? s.table.map((row) => row.map(segmentText).join(" ")).join("\n") : s.text)).join("");

async function open(name) {
  const document = await vscode.workspace.openTextDocument(path.join(workspace, name));
  const editor = await vscode.window.showTextDocument(document);
  return { document, editor };
}

const results = [];
async function check(name, f) {
  try {
    await f();
    results.push(`ok   ${name}`);
  } catch (e) {
    results.push(`FAIL ${name}: ${e.message}`);
  }
}

exports.run = async function () {
  const extension = vscode.extensions.getExtension("qudomino.agda-lsp");
  const { document: goals, editor } = await open("Goals.agda");
  const api = await extension.activate();

  await check("semantic tokens reach the editor", async () => {
    const tokens = await waitFor("semantic tokens", async () => {
      const t = await vscode.commands.executeCommand("vscode.provideDocumentSemanticTokens", goals.uri);
      return t && t.data.length > 0 ? t : undefined;
    });
    assert.ok(tokens.data.length >= 5 * 20, `${tokens.data.length / 5} tokens`);
    const legend = await vscode.commands.executeCommand("vscode.provideDocumentSemanticTokensLegend", goals.uri);
    for (const m of ["postulate", "primitive", "coinductive", "generalizable"]) assert.ok(legend.tokenModifiers.includes(m), m);
  });

  await check("? becomes {! !} in the editor", async () => {
    await waitFor("{! !} for pred", () => goals.getText().includes("pred n = {! !}"));
  });

  await check("hover gives the type of a name, coloured", async () => {
    const markup = await waitFor("hover", () => hoverMarkup(goals, positionOf(goals, "ℕ → ℕ")));
    assert.match(shownText(markup), /Set/);
    assert.match(markup, /<span style="color:#[0-9a-fA-F]+;">/);
  });

  await check("the panel shows the goal under the cursor with its context", async () => {
    const at = positionOf(goals, "{! m + zero !}", 3);
    editor.selection = new vscode.Selection(at, at);
    const g = await waitFor("current goal", async () => {
      const r = await api.goals(editor);
      return r && r.current !== null ? r : undefined;
    });
    assert.notEqual(g.current, null);
    await vscode.commands.executeCommand("agda-lsp.showPanel");
    const shown = await waitFor("panel state", async () => {
      const s = await api.refreshPanel();
      return s && s.goal && s.goal.responses ? s : undefined;
    });
    const text = shown.goal.responses.map((r) => (r.rendered ? segmentText(r.rendered.segments) : "")).join("");
    assert.match(text, /m : /);
    assert.ok(shown.goal.responses.some((r) => r.rendered && r.rendered.segments.some((s) => s.definition)), "names link to their definitions");
  });

  await check("give replaces the hole in the editor", async () => {
    const at = positionOf(goals, "{! m + zero !}", 3);
    editor.selection = new vscode.Selection(at, at);
    await vscode.commands.executeCommand("agda-lsp.give");
    await waitFor("the given term", () => goals.getText().includes("plus-zero m = m + zero"));
  });

  await check("case split rewrites the clause in the editor", async () => {
    const at = positionOf(goals, "pred n = {! !}", 11);
    editor.selection = new vscode.Selection(at, at);
    await vscode.commands.executeCommand("agda-lsp.makeCase", { expr: "n" });
    await waitFor("the split clauses", () => goals.getText().includes("pred zero = ") && goals.getText().includes("pred (suc n) = "));
  });

  require("node:fs").writeFileSync(path.join(workspace, "Refine.agda"), "module Refine where\n\nopen import Nat\n\nf : ℕ → ℕ\nf n = {! suc !}\n");
  const { document: refine, editor: refining } = await open("Refine.agda");
  await check("refine moves the cursor into the new hole once the result is checked", async () => {
    await waitFor("the goal", async () => (await api.goals(refining))?.goals?.length === 1);
    const at = positionOf(refine, "{! suc !}", 3);
    refining.selection = new vscode.Selection(at, at);
    await vscode.commands.executeCommand("agda-lsp.refine");
    await waitFor("the refined term", () => refine.getText().includes("f n = suc {! !}"));
    await waitFor("the cursor in the new hole", () => {
      const hole = refine.getText().indexOf("{! !}");
      const cursor = refine.offsetAt(refining.selection.active);
      return hole >= 0 && cursor > hole && cursor < hole + 5;
    });
  });

  require("node:fs").writeFileSync(path.join(workspace, "Printing.agda"), "module Printing where\n\ndata _≡_ {A : Set} (x : A) : A → Set where\n  refl : x ≡ x\n\npostulate\n  N : Set\n  n : N\n\np : n ≡ n\np = {! !}\n");
  const { editor: printing } = await open("Printing.agda");
  await check("toggling implicit arguments checks the document again with them shown", async () => {
    const goalType = async () => (await api.goals(printing))?.goals?.[0]?.type;
    await waitFor("the goal without implicit arguments", async () => (await goalType()) === "n ≡ n");
    await vscode.commands.executeCommand("agda-lsp.toggleImplicit");
    await waitFor("the goal with implicit arguments", async () => (await goalType()) === "_≡_ {N} n n");
    await vscode.commands.executeCommand("agda-lsp.toggleImplicit");
    await waitFor("the goal without them again", async () => (await goalType()) === "n ≡ n");
  });

  const { document: outline } = await open("Outline.agda");
  await check("hover gives the type of a lambda-bound variable", async () => {
    const text = await waitFor("lambda hover", async () => {
      const t = await hoverText(outline, positionOf(outline, "k → suc k"));
      return t.includes("k : ℕ") ? t : undefined;
    });
    assert.match(text, /k : ℕ/);
  });

  await check("hover gives the type of a module parameter", async () => {
    const text = await waitFor("parameter hover", async () => {
      const t = await hoverText(outline, positionOf(outline, "a₀ : A)"));
      return t.includes("a₀ : A") ? t : undefined;
    });
    assert.match(text, /a₀ : A/);
  });

  await check("the outline and the folds come from Agda's declarations", async () => {
    const symbols = await waitFor("symbols", async () => {
      const found = await vscode.commands.executeCommand("vscode.executeDocumentSymbolProvider", outline.uri);
      return found && found.length ? found : undefined;
    });
    const names = symbols.flatMap(function flat(s) {
      return [s.name, ...(s.children ?? []).flatMap(flat)];
    });
    for (const n of ["f", "R", "lam", "Params"]) assert.ok(names.includes(n), `${n} in ${JSON.stringify(names)}`);
    const folds = await vscode.commands.executeCommand("vscode.executeFoldingRangeProvider", outline.uri);
    assert.ok(folds.some((f) => f.start === positionOf(outline, "record R").line), JSON.stringify(folds));
  });

  const { document: unicode } = await open("Unicode.agda");
  await check("errors are placed after characters outside the BMP", async () => {
    const diagnostics = await waitFor("diagnostics", () => {
      const d = vscode.languages.getDiagnostics(unicode.uri);
      return d.length ? d : undefined;
    });
    assert.ok(diagnostics.some((d) => d.range.start.isEqual(positionOf(unicode, "zeroo"))), JSON.stringify(diagnostics.map((d) => d.range.start)));
  });

  console.log(results.join("\n"));
  if (results.some((r) => r.startsWith("FAIL"))) throw new Error("end-to-end tests failed");
};
