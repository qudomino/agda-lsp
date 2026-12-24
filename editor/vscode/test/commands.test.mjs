import assert from "node:assert/strict";
import fs from "node:fs";
import Module, { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const manifest = JSON.parse(fs.readFileSync(new URL("../package.json", import.meta.url), "utf8"));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

class Emitter {
  listeners = new Set();
  event = (listener) => {
    this.listeners.add(listener);
    return { dispose: () => this.listeners.delete(listener) };
  };
  fire(value) {
    for (const listener of [...this.listeners]) listener(value);
  }
}

class CancellationTokenSource {
  #cancelled = new Emitter();
  token = { isCancellationRequested: false, onCancellationRequested: this.#cancelled.event };
  cancel() {
    this.token.isCancellationRequested = true;
    this.#cancelled.fire();
  }
  dispose() {}
}

const uri = (text) => ({ scheme: "file", fsPath: text.replace("file://", ""), toString: () => text });
const settings = { "server.path": process.execPath, "panel.followEditor": false };
const document = { languageId: "agda", uri: uri("file:///x/Demo.agda"), version: 1, isDirty: false };
const editor = { document, viewColumn: 1, selection: { active: { line: 0, character: 0 } } };
const registered = new Map();
const edited = new Emitter();
const notifications = [];
const statusMessages = [];
const picks = [];
const none = () => ({ dispose() {} });

const vscode = {
  CancellationTokenSource,
  ProgressLocation: { Notification: 15 },
  StatusBarAlignment: { Left: 1 },
  Uri: { parse: uri, file: (path) => uri(`file://${path}`), joinPath: (base) => base },
  RelativePattern: class {},
  commands: { registerCommand: (name, run) => (registered.set(name, run), none()), executeCommand: async () => undefined },
  window: {
    activeTextEditor: editor,
    visibleTextEditors: [],
    createTextEditorDecorationType: none,
    createStatusBarItem: () => ({ show() {}, hide() {}, dispose() {} }),
    registerWebviewViewProvider: (_id, provider) => (provider.resolveWebviewView(webviewView), none()),
    onDidChangeActiveTextEditor: none,
    onDidChangeTextEditorSelection: none,
    onDidChangeActiveColorTheme: none,
    setStatusBarMessage: (text) => void statusMessages.push(text),
    showErrorMessage: async (text) => assert.fail(text),
    showQuickPick: async (items) => {
      picks.push(items);
      return items[0];
    },
    withProgress: async (options, task) => {
      const cancellation = new CancellationTokenSource();
      const shown = { ...options, cancel: () => cancellation.cancel(), ended: false };
      notifications.push(shown);
      await task({ report() {} }, cancellation.token);
      shown.ended = true;
    },
  },
  workspace: {
    textDocuments: [document],
    getConfiguration: () => ({ get: (key, fallback) => settings[key] ?? fallback, inspect: () => undefined }),
    createFileSystemWatcher: () => ({ onDidCreate: none, onDidChange: none, onDidDelete: none, dispose() {} }),
    onDidChangeConfiguration: none,
    onDidCloseTextDocument: none,
    onDidChangeTextDocument: edited.event,
    asRelativePath: (u) => u.fsPath,
  },
};

const posted = [];
const webviewView = {
  visible: true,
  webview: { cspSource: "", asWebviewUri: (u) => u, postMessage: async (message) => posted.push(message), onDidReceiveMessage: none },
  onDidChangeVisibility: none,
  onDidDispose: none,
};

class ResponseError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

const requests = [];
const handlers = new Map();
class LanguageClient {
  code2ProtocolConverter = { asUri: String, asPosition: (p) => p };
  protocol2CodeConverter = { asRange: (r) => r };
  isRunning = () => true;
  start = async () => undefined;
  onNotification(method, handler) {
    handlers.set(method, handler);
  }
  sendRequest(method, params, token) {
    if (method !== "workspace/executeCommand") return Promise.resolve(method === "agda/goals" ? { goals: [], current: null } : []);
    return new Promise((resolve, reject) => {
      requests.push({ ...params.arguments[0], resolve, reject });
      token?.onCancellationRequested(() => reject(new ResponseError(-32800, "the command was aborted")));
    });
  }
}

const stubs = { vscode, "vscode-languageclient/node": { LanguageClient, ResponseError, LSPErrorCodes: { RequestCancelled: -32800 }, TransportKind: { stdio: 0 } } };
const resolveFilename = Module._resolveFilename;
Module._resolveFilename = function (request, ...rest) {
  return request in stubs ? request : resolveFilename.call(this, request, ...rest);
};
for (const [id, exports] of Object.entries(stubs)) Module._cache[id] = { id, filename: id, loaded: true, exports };

const extension = require("../out/extension.js");
await extension.activate({
  extensionUri: uri("file:///extension"),
  extension: { packageJSON: manifest },
  subscriptions: [],
  workspaceState: { get: () => undefined, update: async () => undefined },
});

async function start(name, args) {
  const before = requests.length;
  const finished = registered.get(`agda-lsp.${name}`)(args);
  while (requests.length === before) await sleep(1);
  return { request: requests.at(-1), finished };
}

const quick = await start("auto");
quick.request.resolve(null);
await quick.finished;
await sleep(1100);
assert.equal(notifications.length, 0, "a quick command shows no notification");

const slow = await start("auto");
const other = await start("compute", { expr: "x" });
await sleep(1100);
assert.deepEqual(notifications.map((n) => [n.title, n.cancellable]), [["Agda: running Auto…", true], ["Agda: running Compute normal form…", true]], "a command that has run for a second is named in a notification that can cancel it");
notifications[0].cancel();
await slow.finished;
await sleep(0);
assert.deepEqual(notifications.map((n) => n.ended), [true, false], "cancelling one command leaves the other running");
assert.deepEqual(statusMessages, ["Agda: Auto cancelled"], "a cancelled command shows a status message and no error");
other.request.reject(new ResponseError(-32800, "the command was aborted"));
await other.finished;
assert.equal(statusMessages.at(-1), "Agda: Compute normal form cancelled", "so does a command that the server aborted");

const kinds = (from) => posted.slice(from).map((m) => m.kind).filter((kind) => ["dismissError", "edited", "display"].includes(kind));
let from = posted.length;
const brief = await start("auto");
brief.request.resolve(null);
await brief.finished;
assert.deepEqual(kinds(from), [], "a quick command leaves the error of the one before it until its own answer replaces it");
from = posted.length;
const long = await start("auto");
await sleep(1100);
assert.deepEqual(kinds(from), ["dismissError"], "a command that runs long removes it");
long.request.reject(new ResponseError(-32800, "the command was aborted"));
await long.finished;
from = posted.length;
edited.fire({ document, contentChanges: [] });
edited.fire({ document, contentChanges: [{}] });
assert.deepEqual(posted.slice(from), [{ kind: "edited", uri: "file:///x/Demo.agda" }], "the panel learns of an edit");

document.version = 4;
const display = (fields) => {
  handlers.get("agda/display")({ uri: "file:///x/Demo.agda", display: { kind: "Responses", edited: false, responses: [], ...fields } });
  return posted.at(-1).outdated;
};
assert.equal(display({ version: 4 }), false);
assert.equal(display({ version: 3 }), true, "a result for a text that changed while the command ran is out of date");
assert.equal(display({ version: 3, edited: true }), false, "but not if the command itself changed it");

const failing = await start("auto");
failing.request.reject(new Error("a fault"));
await assert.rejects(failing.finished, /a fault/, "another error is passed on");

settings.backend = "HTML";
const compiling = await start("compile");
assert.deepEqual(picks, [["HTML", "GHC", "GHCNoMain", "JS", "LaTeX", "QuickLaTeX"]], "the list of backends starts with the one in the settings");
assert.equal(compiling.request.backend, "HTML", "which Enter chooses");
compiling.request.resolve(null);
await compiling.finished;

await extension.deactivate();
console.log("commands: passed");
