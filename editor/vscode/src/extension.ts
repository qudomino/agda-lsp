import * as fs from "node:fs";
import * as path from "node:path";
import * as vscode from "vscode";
import { LanguageClient, LanguageClientOptions, ServerOptions, TransportKind } from "vscode-languageclient/node";

import { Decorations } from "./decorations";
import { GoalView, Goals } from "./panel";

let client: LanguageClient | undefined;
let view: GoalView | undefined;
let decorations: Decorations | undefined;

const rewrites = ["AsIs", "Instantiated", "HeadNormal", "Simplified", "Normalised"] as const;
type Rewrite = (typeof rewrites)[number];

interface Args {
  rewrite?: Rewrite;
  computeMode?: string;
  expr?: string;
  backend?: string;
  flag?: boolean;
}

function config(): vscode.WorkspaceConfiguration {
  return vscode.workspace.getConfiguration("agda-lsp");
}

function serverOptions(): ServerOptions {
  return { command: config().get<string>("server.path", "agda-lsp"), transport: TransportKind.stdio };
}

const clientOptions: LanguageClientOptions = {
  documentSelector: [{ scheme: "file", language: "agda" }],
  synchronize: { configurationSection: "agda-lsp" },
};

function serverBinary(): string | undefined {
  const command = config().get<string>("server.path", "agda-lsp");
  if (path.isAbsolute(command)) return command;
  for (const dir of (process.env.PATH ?? "").split(path.delimiter)) {
    const candidate = path.join(dir, command);
    if (fs.existsSync(candidate)) return candidate;
  }
  return undefined;
}

let watched: string | undefined;

function watchServer(): void {
  const binary = serverBinary();
  if (binary === watched) return;
  if (watched) fs.unwatchFile(watched);
  watched = binary;
  if (!binary) return;
  fs.watchFile(binary, { interval: 2000 }, (now, before) => {
    if (now.mtimeMs !== before.mtimeMs && now.size > 0) void restart();
  });
}

async function start(): Promise<void> {
  watchServer();
  client = new LanguageClient("agda-lsp", "Agda", serverOptions(), clientOptions);
  try {
    await client.start();
    client.onNotification("agda/checked", (p: { uri: string }) => {
      if (vscode.window.activeTextEditor?.document.uri.toString() === vscode.Uri.parse(p.uri).toString()) view?.refreshSoon();
      decorations?.refreshVisible();
    });
    client.onNotification("agda/display", (p: { uri: string; display: unknown }) => view?.showDisplay(p.display));
    view?.refreshSoon();
    decorations?.refreshVisible();
  } catch (e) {
    void vscode.window.showErrorMessage(
      `Could not start agda-lsp: ${e instanceof Error ? e.message : String(e)}. Set agda-lsp.server.path to the agda-lsp executable.`,
    );
  }
}

async function stop(): Promise<void> {
  const running = client;
  client = undefined;
  if (running?.isRunning()) await running.stop();
}

async function restart(): Promise<void> {
  await stop();
  await start();
}

function agdaEditor(): vscode.TextEditor | undefined {
  const editor = vscode.window.activeTextEditor;
  return editor?.document.languageId === "agda" ? editor : undefined;
}

async function goals(editor: vscode.TextEditor): Promise<Goals | undefined> {
  if (!client?.isRunning()) return undefined;
  return client.sendRequest<Goals>("agda/goals", {
    textDocument: { uri: client.code2ProtocolConverter.asUri(editor.document.uri) },
    position: client.code2ProtocolConverter.asPosition(editor.selection.active),
  });
}

async function run(command: string, args: Args = {}): Promise<void> {
  const editor = agdaEditor();
  if (!editor || !client?.isRunning()) return;
  view?.show(false);
  await client.sendRequest("workspace/executeCommand", {
    command: "agda.run",
    arguments: [
      {
        uri: client.code2ProtocolConverter.asUri(editor.document.uri),
        position: client.code2ProtocolConverter.asPosition(editor.selection.active),
        command,
        rewrite: args.rewrite ?? config().get<Rewrite>("rewrite", "Simplified"),
        computeMode: args.computeMode ?? config().get<string>("computeMode", "DefaultCompute"),
        expr: args.expr,
        backend: args.backend ?? config().get<string>("backend", "GHC"),
        flag: args.flag ?? false,
      },
    ],
  });
}

async function holeText(editor: vscode.TextEditor): Promise<string | undefined> {
  const g = await goals(editor);
  const goal = g?.goals.find((x) => x.id === g.current);
  if (!goal || !client) return undefined;
  const text = editor.document.getText(client.protocol2CodeConverter.asRange(goal.range));
  return text.startsWith("{!") && text.endsWith("!}") ? text.slice(2, -2).trim() : "";
}

function goalCommand(command: string, prompt?: string): (args?: Args) => Promise<void> {
  return async (args = {}) => {
    const editor = agdaEditor();
    if (!editor) return;
    let expr = args.expr;
    if (expr === undefined && prompt) {
      const inside = await holeText(editor);
      if (inside === "") {
        expr = await vscode.window.showInputBox({ prompt });
        if (expr === undefined) return;
      }
    }
    await run(command, { ...args, expr });
  };
}

function goalOrTopLevel(inGoal: string, topLevel: string, prompt: string, emptyGoalPrompt = true): (args?: Args) => Promise<void> {
  return async (args = {}) => {
    const editor = agdaEditor();
    if (!editor) return;
    const inside = await holeText(editor);
    let expr = args.expr;
    if (inside === undefined) {
      expr ??= await vscode.window.showInputBox({ prompt });
      if (expr === undefined) return;
      await run(topLevel, { ...args, expr });
    } else {
      if (expr === undefined && inside === "" && emptyGoalPrompt) {
        expr = await vscode.window.showInputBox({ prompt });
        if (expr === undefined) return;
      }
      await run(inGoal, { ...args, expr });
    }
  };
}

function topLevel(command: string, prompt: string): (args?: Args) => Promise<void> {
  return async (args = {}) => {
    const expr = args.expr ?? (await vscode.window.showInputBox({ prompt }));
    if (expr !== undefined) await run(command, { ...args, expr });
  };
}

async function jumpToGoal(direction: 1 | -1): Promise<void> {
  const editor = agdaEditor();
  if (!editor || !client) return;
  const g = await goals(editor);
  const c = client;
  const ranges = (g?.goals ?? []).map((x) => c.protocol2CodeConverter.asRange(x.range)).sort((a, b) => a.start.compareTo(b.start));
  if (ranges.length === 0) {
    void vscode.window.showInformationMessage("This document has no goals.");
    return;
  }
  const at = editor.selection.active;
  const target =
    direction === 1 ? (ranges.find((r) => r.start.isAfter(at)) ?? ranges[0]) : ([...ranges].reverse().find((r) => r.end.isBefore(at)) ?? ranges[ranges.length - 1]);
  const inside = target.start.translate(0, editor.document.getText(target).startsWith("{!") ? 3 : 0);
  editor.selection = new vscode.Selection(inside, inside);
  editor.revealRange(target, vscode.TextEditorRevealType.InCenterIfOutsideViewport);
}

async function setRewrite(): Promise<void> {
  const pick = await vscode.window.showQuickPick([...rewrites], { placeHolder: "Normalisation for goals, contexts and types" });
  if (pick) await config().update("rewrite", pick, vscode.ConfigurationTarget.Global);
}

export async function activate(context: vscode.ExtensionContext): Promise<void> {
  view = new GoalView(() => client);
  decorations = new Decorations(() => client);
  context.subscriptions.push(decorations);
  const register = (name: string, f: (...a: never[]) => unknown) => context.subscriptions.push(vscode.commands.registerCommand(`agda-lsp.${name}`, f));
  context.subscriptions.push(vscode.window.registerWebviewViewProvider(GoalView.id, view, { webviewOptions: { retainContextWhenHidden: true } }));

  register("load", () => run("load"));
  register("metas", (a?: Args) => run("metas", a));
  register("constraints", (a?: Args) => run("constraints", a));
  register("solve", async (a?: Args) => {
    const editor = agdaEditor();
    if (editor && (await holeText(editor)) !== undefined) await run("solveOne", a);
    else await run("solveAll", a);
  });
  register("auto", async (a?: Args) => {
    const editor = agdaEditor();
    if (editor && (await holeText(editor)) !== undefined) await run("autoOne", a);
    else await run("autoAll", a);
  });
  register("infer", goalOrTopLevel("infer", "inferToplevel", "Expression to infer the type of"));
  register("compute", goalOrTopLevel("compute", "computeToplevel", "Expression to normalise"));
  register("moduleContents", goalOrTopLevel("moduleContents", "moduleContentsToplevel", "Module name (empty for the current module)", false));
  register("searchAbout", topLevel("searchAbout", "Names and substrings to search for"));
  register("whyInScope", goalOrTopLevel("whyInScope", "whyInScopeToplevel", "Name"));
  register("compile", async (a?: Args) => {
    const backend = a?.backend ?? (await vscode.window.showQuickPick(["GHC", "GHCNoMain", "JS", "LaTeX", "QuickLaTeX", "HTML"], { placeHolder: "Backend" }));
    if (backend) await run("compile", { ...a, backend });
  });
  register("toggleImplicit", () => run("toggleImplicit"));
  register("toggleIrrelevant", () => run("toggleIrrelevant"));
  register("version", () => run("version"));
  register("give", goalCommand("give", "Expression to give"));
  register("refine", goalCommand("refineOrIntro"));
  register("intro", goalCommand("intro"));
  register("elaborateGive", goalCommand("elaborateGive", "Expression to elaborate and give"));
  register("makeCase", goalCommand("makeCase", "Variables to split on (empty: introduce the arguments)"));
  register("helperFunction", goalCommand("helperFunction", "Application to make a helper function of"));
  register("goalType", goalCommand("goalType"));
  register("context", goalCommand("context"));
  register("goalTypeContext", goalCommand("goalTypeContext"));
  register("goalTypeContextInfer", goalCommand("goalTypeContextInfer", "Expression to infer the type of"));
  register("goalTypeContextCheck", goalCommand("goalTypeContextCheck", "Expression to check against the goal"));
  register("nextGoal", () => jumpToGoal(1));
  register("previousGoal", () => jumpToGoal(-1));
  register("abort", async () => {
    if (client?.isRunning()) await client.sendRequest("agda/abort", {});
  });
  register("restart", restart);
  register("showPanel", () => view?.show(true));
  register("setRewrite", setRewrite);

  context.subscriptions.push(
    vscode.window.onDidChangeTextEditorSelection((e) => {
      if (e.textEditor === vscode.window.activeTextEditor) view?.refreshSoon();
    }),
    vscode.window.onDidChangeActiveTextEditor((e) => {
      view?.refreshSoon();
      void decorations?.refresh(e);
    }),
    vscode.workspace.onDidChangeConfiguration((e) => {
      if (e.affectsConfiguration("agda-lsp.server")) void restart();
      if (e.affectsConfiguration("agda-lsp.rewrite")) view?.refreshSoon();
      if (e.affectsConfiguration("agda-lsp.decorations")) decorations?.refreshVisible();
    }),
  );
  await start();
}

export function deactivate(): Promise<void> {
  if (watched) fs.unwatchFile(watched);
  return stop();
}
