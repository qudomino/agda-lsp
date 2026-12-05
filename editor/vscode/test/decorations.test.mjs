import assert from "node:assert/strict";
import Module from "node:module";

const set = new Map();
const vscode = {
  window: { createTextEditorDecorationType: (style) => ({ style, dispose() {} }), visibleTextEditors: [] },
  workspace: { getConfiguration: () => ({ get: (_key, fallback) => fallback }) },
};
const resolve = Module._resolveFilename;
Module._resolveFilename = function (request, ...rest) {
  return request === "vscode" ? "vscode" : resolve.call(this, request, ...rest);
};
Module._cache.vscode = { id: "vscode", filename: "vscode", loaded: true, exports: vscode };
const { Decorations } = Module.createRequire(import.meta.url)("../out/decorations.js");

const editor = (name, delay) => ({
  name,
  delay,
  document: { languageId: "agda", uri: name },
  setDecorations: (type, ranges) => set.set(`${name}:${type.style.backgroundColor ?? ""}`, ranges),
});
const left = editor("left", 50);
const right = editor("right", 10);
vscode.window.visibleTextEditors = [left, right];
const client = {
  isRunning: () => true,
  code2ProtocolConverter: { asUri: (u) => u },
  protocol2CodeConverter: { asRange: (r) => r },
  sendRequest: (_method, { textDocument }) =>
    new Promise((ok) => setTimeout(() => ok([{ kind: "Hole", range: textDocument.uri }]), textDocument.uri === "left" ? 50 : 10)),
};
const decorations = new Decorations(() => client);
decorations.refreshVisible();
await new Promise((r) => setTimeout(r, 200));
const holes = [...set].filter(([, ranges]) => ranges.length).map(([key]) => key.split(":")[0]).sort();
assert.deepEqual(holes, ["left", "right"], "both visible editors get their decorations");
console.log("decorations: passed");
