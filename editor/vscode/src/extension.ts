import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as vscode from "vscode";
import { LanguageClient, LanguageClientOptions, ServerOptions, TransportKind } from "vscode-languageclient/node";

import { cancellable } from "./cancellable";
import { Decorations } from "./decorations";
import { agdaLanguages, Display, GoalView, Goals, isAgda, openDefinition, PanelSettings, Printing, printingOptions } from "./panel";
import { codeHtml, HoverSegment, rowsHtml } from "./hoverHtml";
import { Lifecycle } from "./lifecycle";
import { editedRegion, firstHoleIn, followRegion, Region } from "./editRegion";
import { agdaStyles, Style } from "./themeColours";
import { ancestors, distinctServers, expandHome, findVersionFile, idOf, installedServers, matchedAgda, output, resolve, Server, Settings, versionFileName } from "./versions";

let client: LanguageClient | undefined;
let view: GoalView | undefined;
let decorations: Decorations | undefined;
let state: vscode.Memento | undefined;
let titles = new Map<string, string>();

function currentRewrite(): Rewrite {
  return state?.get<Rewrite>("agda-lsp.rewrite") ?? config().get<Rewrite>("rewrite", "Simplified");
}

function currentComputeMode(): string {
  return state?.get<string>("agda-lsp.computeMode") ?? config().get<string>("computeMode", "DefaultCompute");
}

function chosenPrinting(): Printing {
  return state?.get<Printing>("agda-lsp.printing") ?? {};
}

const rewrites = ["AsIs", "Instantiated", "HeadNormal", "Simplified", "Normalised"] as const;
type Rewrite = (typeof rewrites)[number];

interface Args {
  prefix?: number;
  rewrite?: Rewrite;
  computeMode?: string;
  expr?: string;
  backend?: string;
  flag?: boolean;
}

function config(): vscode.WorkspaceConfiguration {
  return vscode.workspace.getConfiguration("agda-lsp");
}

function panelSettings(): PanelSettings {
  const chosen = chosenPrinting();
  return { rewrite: currentRewrite(), computeMode: currentComputeMode(), printing: Object.fromEntries(printingOptions.map((o) => [o.name, chosen[o.name] ?? o.byDefault])), onLoad: config().get<string>("checkOn", "edit") === "load" };
}

async function choose(name: "rewrite" | "computeMode", value: string): Promise<void> {
  await state?.update(`agda-lsp.${name}`, value);
  view?.settingsChanged();
  view?.refreshSoon();
}

async function setPrinting(option: string, on?: boolean): Promise<void> {
  const chosen = chosenPrinting();
  await state?.update("agda-lsp.printing", { ...chosen, [option]: on ?? !panelSettings().printing[option] });
  view?.settingsChanged();
  if (client?.isRunning()) await client.sendNotification("workspace/didChangeConfiguration", { settings: { "agda-lsp": { printing: chosenPrinting() } } });
}

let status: vscode.StatusBarItem | undefined;
let current: Server | undefined;

function heapLimit(): string | undefined {
  const setting = config().get<string>("server.maxHeap", "").trim();
  if (setting === "0") return undefined;
  if (/^\d+[KMG]?$/i.test(setting)) return setting;
  return `${Math.max(1, Math.floor(os.totalmem() / 2 / 2 ** 30))}G`;
}

function serverOptions(server: Server): ServerOptions {
  const limit = heapLimit();
  return {
    command: server.command,
    args: limit ? ["+RTS", `-M${limit}`, "-RTS"] : [],
    transport: TransportKind.stdio,
    options: { env: { ...process.env, ...server.env } },
  };
}

function projectDirectory(): string | undefined {
  const folder = vscode.workspace.workspaceFolders?.[0];
  if (folder?.uri.scheme === "file") return folder.uri.fsPath;
  const document = vscode.window.activeTextEditor?.document;
  return document?.uri.scheme === "file" ? path.dirname(document.uri.fsPath) : undefined;
}

function setInWorkspace(key: string): boolean {
  const inspected = config().inspect<string>(key);
  return Boolean(inspected?.workspaceValue || inspected?.workspaceFolderValue);
}

function pathSetting(key: string, otherwise: string): string {
  return expandHome(config().get<string>(key, otherwise));
}

function specificity(key: string): number {
  const inspected = config().inspect<string>(key);
  if (inspected?.workspaceFolderValue !== undefined) return 3;
  if (inspected?.workspaceValue !== undefined) return 2;
  if (inspected?.globalValue !== undefined) return 1;
  return 0;
}

function settings(): Settings {
  const agdaVersion = config().get<string>("agdaVersion", "");
  const configured = {
    serverPath: pathSetting("server.path", "agda-lsp"),
    agdaVersion,
    agda: matchedAgda({ agdaVersion, versionScope: specificity("agdaVersion"), agda: pathSetting("agda", ""), agdaScope: specificity("agda") }),
    env: config().get<Record<string, string>>("server.env", {}),
  };
  if (setInWorkspace("agda") || setInWorkspace("agdaVersion")) return configured;
  const dir = projectDirectory();
  const pinned = dir ? findVersionFile(dir) : undefined;
  return pinned ? { ...configured, agdaVersion: pinned.id, versionFile: pinned.file } : configured;
}

let versionFileWatchers: vscode.Disposable[] = [];

function watchVersionFiles(): void {
  for (const watcher of versionFileWatchers) watcher.dispose();
  const dir = projectDirectory();
  versionFileWatchers = (dir ? ancestors(dir) : []).map((candidate) => {
    const watcher = vscode.workspace.createFileSystemWatcher(new vscode.RelativePattern(vscode.Uri.file(candidate), versionFileName));
    const changed = () => void restart();
    watcher.onDidCreate(changed);
    watcher.onDidChange(changed);
    watcher.onDidDelete(changed);
    return watcher;
  });
}

interface RichHover {
  range: { start: { line: number; character: number }; end: { line: number; character: number } };
  parts: ({ text: string } | { code: HoverSegment[] } | { rows: HoverSegment[][][] })[];
}

let styles: Promise<Record<string, Style>> | undefined;

function hoverStyles(): Promise<Record<string, Style>> {
  styles ??= agdaStyles().catch(() => ({}));
  return styles;
}

async function richHover(document: vscode.TextDocument, position: vscode.Position, token: vscode.CancellationToken): Promise<vscode.Hover | undefined> {
  const c = client;
  if (!c?.isRunning()) return undefined;
  const rich = await c
    .sendRequest<RichHover | null>("agda/hover", { textDocument: { uri: c.code2ProtocolConverter.asUri(document.uri) }, position: c.code2ProtocolConverter.asPosition(position) }, token)
    .catch(() => null);
  if (!rich) return undefined;
  const palette = await hoverStyles();
  const markdown = new vscode.MarkdownString();
  markdown.supportHtml = true;
  markdown.isTrusted = { enabledCommands: ["agda-lsp.openDefinition"] };
  const link = (definition: { file: string; module: string; offset: number }) =>
    `command:agda-lsp.openDefinition?${encodeURIComponent(JSON.stringify([{ from: document.uri.toString(), ...definition }]))}`;
  for (const part of rich.parts) {
    if ("text" in part) {
      markdown.appendMarkdown(`${part.text}\n\n`);
      continue;
    }
    if ("rows" in part) {
      markdown.appendMarkdown(`${rowsHtml(part.rows, palette, link)}\n\n`);
      continue;
    }
    markdown.appendMarkdown(`${codeHtml(part.code, palette, link)}\n\n`);
  }
  return new vscode.Hover(markdown, c.protocol2CodeConverter.asRange(rich.range));
}

async function build(id: string): Promise<void> {
  const source = pathSetting("sourceDirectory", "");
  if (!source) {
    void vscode.window.showErrorMessage(`Set agda-lsp.sourceDirectory to the agda-lsp repository, or run scripts/install.sh --agda ${id} --no-extension there.`);
    return;
  }
  const execution = new vscode.ProcessExecution(path.join(source, "scripts", "install.sh"), ["--agda", id, "--no-extension"], { cwd: source });
  const task = new vscode.Task({ type: "agda-lsp", build: id }, vscode.workspace.workspaceFolders?.[0] ?? vscode.TaskScope.Workspace, `build agda-lsp for Agda ${id}`, "agda-lsp", execution);
  let running: vscode.TaskExecution | undefined;
  const done = vscode.tasks.onDidEndTaskProcess((e) => {
    if (e.execution !== running) return;
    done.dispose();
    if (e.exitCode === 0) void restart();
    else void vscode.window.showErrorMessage(`Building agda-lsp for Agda ${id} failed; its output is in the task's terminal.`);
  });
  running = await vscode.tasks.executeTask(task);
}

async function chooseAgda(): Promise<void> {
  const servers = await Promise.all(
    distinctServers(installedServers(pathSetting("server.path", "agda-lsp"))).map(async (s) => ({
      ...s,
      agda: /^\d+\.\d+/.test(s.id)
        ? undefined
        : await output(s.path, ["--agda", "--version"]).then((o) => /Agda version (\d+(?:\.\d+)*)/.exec(o)?.[1]).catch(() => undefined),
    })),
  );
  type Item = vscode.QuickPickItem & { action: () => Thenable<void> };
  const target = vscode.workspace.workspaceFolders ? vscode.ConfigurationTarget.Workspace : vscode.ConfigurationTarget.Global;
  const set = async (agdaVersion: string, agda: string) => {
    await config().update("agdaVersion", agdaVersion || undefined, target);
    await config().update("agda", agda || undefined, target);
  };
  const items: Item[] = [
    { label: "Match an agda executable…", description: "use the server built from the same Agda, sharing its interface files", action: async () => {
      const picked = await vscode.window.showOpenDialog({ canSelectMany: false, openLabel: "Use this agda" });
      if (picked?.[0]) await set("", picked[0].fsPath);
    } },
    ...servers.map((s) => ({
      label: s.agda ? `Agda ${s.agda} in development, commit ${s.id}` : `Agda ${s.id}`,
      description: s.aliases.length ? `also for an agda built from commit ${s.aliases.join(", ")}` : undefined,
      detail: s.path,
      action: async () => {
        if (current?.versionFile) fs.writeFileSync(current.versionFile, `${s.id}\n`);
        else {
          await config().update("agdaVersion", s.id, target);
          await config().update("agda", "", target);
        }
      },
    })),
    { label: "Default", description: pathSetting("server.path", "agda-lsp"), action: () => set("", "") },
  ];
  const folder = vscode.workspace.workspaceFolders?.[0];
  if (current && !current.versionFile && current.label && folder?.uri.scheme === "file" && !setInWorkspace("agda") && !setInWorkspace("agdaVersion")) {
    const file = path.join(folder.uri.fsPath, versionFileName);
    const id = idOf(current.label);
    items.push({ label: `Pin Agda ${id} in ${versionFileName}`, description: file, action: async () => fs.writeFileSync(file, `${id}\n`) });
  }
  const pick = await vscode.window.showQuickPick(items, { placeHolder: current ? `In use: Agda ${current.label}` : "Agda version for this workspace" });
  if (pick) await pick.action();
}

const clientOptions: LanguageClientOptions = {
  documentSelector: [
    ...agdaLanguages.map((language) => ({ scheme: "file", language })),
    { scheme: "file", language: "agda-lib" },
  ],
  middleware: {
    provideHover: async (document, position, token, next) => {
      const rich = await richHover(document, position, token);
      return rich ?? next(document, position, token);
    },
    provideCodeActions: async (document, range, context, token, next) => {
      const actions = await next(document, range, context, token);
      return actions?.map((a) => {
        const command = a instanceof vscode.CodeAction ? a.command : a;
        const args = command?.arguments?.[0] as { command?: string } | undefined;
        if (command?.command !== "agda.run" || !args?.command) return a;
        const local = { title: command.title, command: `agda-lsp.${clientCommand(args.command)}` };
        if (a instanceof vscode.CodeAction) {
          a.command = local;
          return a;
        }
        return local;
      });
    },
  },
  synchronize: { configurationSection: "agda-lsp" },
};

clientOptions.middleware!.workspace = {
  didChangeConfiguration: async (sections, next) => {
    if (restarting > 0 || !client?.isRunning()) return;
    await next(sections).catch(() => undefined);
  },
  configuration: async (params, token, next) => {
    const answers = await next(params, token);
    if (!Array.isArray(answers)) return answers;
    return answers.map((answer, i) => (params.items[i]?.section === "agda-lsp" && answer && typeof answer === "object" ? { ...answer, printing: chosenPrinting() } : answer));
  },
};

let watched: string | undefined;

function watchServer(binary: string): void {
  if (binary === watched) return;
  if (watched) fs.unwatchFile(watched);
  watched = binary;
  if (!binary) return;
  fs.watchFile(binary, { interval: 2000 }, (now, before) => {
    if (now.mtimeMs !== before.mtimeMs && now.size > 0) void restart();
  });
}

async function start(): Promise<void> {
  watchVersionFiles();
  let resolved;
  try {
    resolved = await resolve(settings());
  } catch (e) {
    void vscode.window.showErrorMessage(`agda-lsp: ${e instanceof Error ? e.message : String(e)}`);
    return;
  }
  if (resolved.kind === "missing") {
    if (status) status.text = `$(warning) Agda ${resolved.label}`;
    const answer = await vscode.window.showErrorMessage(`There is no agda-lsp built for Agda ${resolved.label}.`, "Build it", "Choose another");
    if (answer === "Build it") await build(resolved.id);
    if (answer === "Choose another") await chooseAgda();
    return;
  }
  current = resolved.server;
  if (status) {
    status.text = current.label ? `Agda ${current.label}` : "Agda";
    status.tooltip = `agda-lsp: ${current.command}${current.versionFile ? `\nVersion from ${current.versionFile}` : ""}`;
  }
  watchServer(current.command);
  client = new LanguageClient("agda-lsp", "Agda", serverOptions(current), clientOptions);
  try {
    await client.start();
    client.onNotification("agda/checked", (p: { uri: string; version: number }) => {
      const uri = vscode.Uri.parse(p.uri).toString();
      lastChecked.set(uri, Math.max(p.version, lastChecked.get(uri) ?? p.version));
      for (const waiter of [...checkWaiters]) waiter(uri, p.version);
      view?.checked(p.uri);
      if (vscode.window.activeTextEditor?.document.uri.toString() === vscode.Uri.parse(p.uri).toString()) view?.refreshSoon();
      decorations?.refreshVisible();
    });
    client.onNotification("agda/progress", (p: { uri: string; version: number; message?: string; done?: boolean }) => view?.progressed(p));
    client.onNotification("agda/display", (p: { uri: string; display: Display }) => {
      view?.showDisplay(p.uri, p.display);
      copyHelper(p.display);
    });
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
  await running?.stop().catch(() => undefined);
}

const lifecycle = new Lifecycle();

const restartOnce = lifecycle.coalesced(async () => {
  await stop();
  await start();
});

let restarting = 0;

async function restart(): Promise<void> {
  restarting++;
  try {
    await restartOnce();
  } finally {
    restarting--;
  }
}

function agdaEditor(): vscode.TextEditor | undefined {
  const editor = vscode.window.activeTextEditor;
  return isAgda(editor?.document) ? editor : undefined;
}

async function goals(editor: vscode.TextEditor): Promise<Goals | undefined> {
  if (!client?.isRunning()) return undefined;
  return client.sendRequest<Goals>("agda/goals", {
    textDocument: { uri: client.code2ProtocolConverter.asUri(editor.document.uri) },
    position: client.code2ProtocolConverter.asPosition(editor.selection.active),
  });
}

// agda-mode shows the results of these commands as they are when no prefix is given (agda2-mode.el, agda2-maybe-normalised-asis).
const asIsWithoutPrefix = new Set(["helperFunction", "autoOne", "autoAll", "metas", "solveAll"]);

const backends = ["GHC", "GHCNoMain", "JS", "LaTeX", "QuickLaTeX", "HTML"];

const movesToNewHole = new Set(["give", "refineOrIntro", "elaborateGive", "intro", "autoOne", "makeCase"]);

async function run(command: string, args: Args = {}): Promise<void> {
  const editor = agdaEditor();
  if (!editor || !client?.isRunning()) return;
  view?.show(false);
  const edit = movesToNewHole.has(command) ? trackEdit(editor.document) : undefined;
  const c = client;
  const request = {
    command: "agda.run",
    arguments: [
      {
        uri: client.code2ProtocolConverter.asUri(editor.document.uri),
        position: client.code2ProtocolConverter.asPosition(editor.selection.active),
        command,
        rewrite: args.rewrite ?? (asIsWithoutPrefix.has(command) ? "AsIs" : currentRewrite()),
        computeMode: args.computeMode ?? currentComputeMode(),
        expr: args.expr,
        backend: args.backend,
        flag: args.flag ?? false,
      },
    ],
  };
  const name = clientCommand(command);
  const result = await cancellable(titles.get(`agda-lsp.${name}`) ?? name, (token) => c.sendRequest<{ edited?: boolean } | null>("workspace/executeCommand", request, token), () => view?.dismissError());
  if (result === undefined) {
    view?.dismissError();
    view?.refreshSoon();
  }
  if (edit) void moveToNewHole(editor, edit, result?.edited === true);
}

const checkWaiters = new Set<(uri: string, version: number) => void>();
const lastChecked = new Map<string, number>();

function checkOf(document: vscode.TextDocument, version: number): Promise<boolean> {
  return new Promise((resolve) => {
    const uri = document.uri.toString();
    if ((lastChecked.get(uri) ?? -1) >= version) {
      resolve(true);
      return;
    }
    const finish = (checked: boolean) => {
      checkWaiters.delete(waiter);
      closed.dispose();
      resolve(checked);
    };
    const waiter = (checkedUri: string, checkedVersion: number) => {
      if (checkedUri === uri && checkedVersion >= version) finish(true);
    };
    const closed = vscode.workspace.onDidCloseTextDocument((d) => {
      if (d === document) finish(false);
    });
    checkWaiters.add(waiter);
  });
}

interface TrackedEdit {
  region(): Region | undefined;
  dispose(): void;
}

function trackEdit(document: vscode.TextDocument): TrackedEdit {
  let region: Region | undefined;
  const listener = vscode.workspace.onDidChangeTextDocument((e) => {
    if (e.document !== document || e.contentChanges.length === 0) return;
    region = region ? followRegion(region, e.contentChanges) : editedRegion(e.contentChanges);
  });
  return { region: () => region, dispose: () => listener.dispose() };
}

async function moveToNewHole(editor: vscode.TextEditor, edit: TrackedEdit, edited: boolean): Promise<void> {
  try {
    if (!edited) return;
    const document = editor.document;
    for (;;) {
      if (!(await checkOf(document, document.version))) return;
      const region = edit.region();
      const c = client;
      if (!region || !c || vscode.window.activeTextEditor !== editor) return;
      const g = await goals(editor);
      if (!g || !g.loaded) return;
      const holes = g.goals.map((goal) => {
        const range = c.protocol2CodeConverter.asRange(goal.range);
        return { offset: document.offsetAt(range.start), text: document.getText(range) };
      });
      const inside = holes.filter((h) => h.offset >= region.from && h.offset < region.to);
      if (inside.some((h) => !h.text.startsWith("{!"))) continue;
      const target = firstHoleIn(region, holes);
      if (target === undefined) return;
      const position = document.positionAt(target);
      editor.selection = new vscode.Selection(position, position);
      editor.revealRange(new vscode.Range(position, position), vscode.TextEditorRevealType.InCenterIfOutsideViewport);
      return;
    }
  } finally {
    edit.dispose();
  }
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
  if (pick) {
    await choose("rewrite", pick);
  }
}

const clientCommands: Record<string, string> = {
  autoOne: "auto",
  autoAll: "auto",
  solveOne: "solve",
  solveAll: "solve",
  refineOrIntro: "refine",
  inferToplevel: "infer",
  computeToplevel: "compute",
  moduleContentsToplevel: "moduleContents",
  whyInScopeToplevel: "whyInScope",
};

function clientCommand(server: string): string {
  return clientCommands[server] ?? server;
}

function copyHelper(display: unknown): void {
  const d = display as { name?: string; responses?: { rendered?: { segments?: { text: string }[] } }[] };
  if (d?.name !== "helperFunction") return;
  const segments = d.responses?.find((r) => r.rendered)?.rendered?.segments;
  if (!segments) return;
  void vscode.env.clipboard.writeText(segments.map((x) => x.text).join("").trim());
  void vscode.window.setStatusBarMessage("Agda: the helper function's type is on the clipboard", 4000);
}

export interface Api {
  goals(editor: vscode.TextEditor): Promise<Goals | undefined>;
  refreshPanel(): Promise<unknown>;
}

export async function activate(context: vscode.ExtensionContext): Promise<Api> {
  state = context.workspaceState;
  titles = new Map((context.extension.packageJSON as { contributes: { commands: { command: string; title: string }[] } }).contributes.commands.map((c) => [c.command, c.title]));
  view = new GoalView(context.extensionUri, () => client, panelSettings, {
    rewrite: (value) => choose("rewrite", value),
    computeMode: (value) => choose("computeMode", value),
    printing: setPrinting,
  });
  decorations = new Decorations(() => client);
  context.subscriptions.push(decorations);
  const register = (name: string, f: (...a: never[]) => unknown) => context.subscriptions.push(vscode.commands.registerCommand(`agda-lsp.${name}`, f));
  context.subscriptions.push(vscode.window.registerWebviewViewProvider(GoalView.id, view, { webviewOptions: { retainContextWhenHidden: true } }));

  register("load", () => run("load"));
  register("metas", (a?: Args) => run("metas", a));
  register("constraints", (a?: Args) => run("constraints", a));
  register("solve", async (a: Args = {}) => {
    const editor = agdaEditor();
    const inGoal = editor !== undefined && (await holeText(editor)) !== undefined;
    const prefixed = a.prefix ? (inGoal ? ["Instantiated", "Normalised", "HeadNormal"] : ["Simplified", "Normalised", "HeadNormal"])[Math.min(a.prefix, 3) - 1] : undefined;
    await run(inGoal ? "solveOne" : "solveAll", { ...a, rewrite: (prefixed as Rewrite | undefined) ?? a.rewrite });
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
    const backend = a?.backend ?? (await vscode.window.showQuickPick([...new Set([config().get<string>("backend", "GHC"), ...backends])], { placeHolder: "Backend" }));
    if (!backend) return;
    const editor = agdaEditor();
    if (editor?.document.isDirty) await editor.document.save();
    await run("compile", { ...a, backend });
  });
  register("toggleImplicit", () => setPrinting("show-implicit"));
  register("toggleIrrelevant", () => setPrinting("show-irrelevant"));
  register("showImplicit", () => setPrinting("show-implicit", true));
  register("hideImplicit", () => setPrinting("show-implicit", false));
  register("showIrrelevant", () => setPrinting("show-irrelevant", true));
  register("hideIrrelevant", () => setPrinting("show-irrelevant", false));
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
  register("checkProject", async () => {
    const editor = agdaEditor();
    const c = client;
    if (!editor || !c?.isRunning()) {
      void vscode.window.showInformationMessage("Open an Agda file of the project to check it.");
      return;
    }
    const uri = c.code2ProtocolConverter.asUri(editor.document.uri);
    const result = (await c.sendRequest("workspace/executeCommand", { command: "agda.checkProject", arguments: [{ uri }] })) as { modules: number; withProblems: number } | null;
    if (result)
      void vscode.window.showInformationMessage(
        result.withProblems
          ? `Checked ${result.modules} modules that are not open; ${result.withProblems} have errors or warnings (see Problems).`
          : `Checked ${result.modules} modules that are not open; none has errors or warnings.`,
      );
  });
  register("showPanel", () => view?.show(true));
  register("openDefinition", async (a?: { from: string; file: string; module: string; offset: number }) => {
    if (a && client?.isRunning()) await openDefinition(client, vscode.Uri.parse(a.from), { file: a.file, module: a.module, offset: a.offset });
  });
  register("setRewrite", setRewrite);
  register("chooseAgda", chooseAgda);
  status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 50);
  status.command = "agda-lsp.chooseAgda";
  status.text = "Agda";
  context.subscriptions.push(status, { dispose: () => versionFileWatchers.forEach((w) => w.dispose()) });
  let wasAgda = false;
  let panelShownWhenLeft = true;
  const followEditor = async () => {
    const editor = vscode.window.activeTextEditor;
    if (!editor || editor.viewColumn === undefined) return;
    if (editor.document.languageId === "agda-lib") {
      await vscode.commands.executeCommand("setContext", "agda-lsp.active", false);
      status?.show();
      return;
    }
    const active = isAgda(editor.document);
    const entering = active && !wasAgda;
    const leaving = !active && wasAgda;
    wasAgda = active;
    const panelWasVisible = view?.visible ?? false;
    if (leaving) panelShownWhenLeft = panelWasVisible;
    await vscode.commands.executeCommand("setContext", "agda-lsp.active", active);
    if (active) status?.show();
    else status?.hide();
    if (!config().get<boolean>("panel.followEditor", true)) return;
    if (entering && panelShownWhenLeft && !panelWasVisible) view?.show(false);
    else if (!active && panelWasVisible) await vscode.commands.executeCommand("workbench.action.closeAuxiliaryBar");
  };
  void followEditor();
  context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(() => void followEditor()));

  context.subscriptions.push(
    vscode.window.onDidChangeTextEditorSelection((e) => {
      if (e.textEditor === vscode.window.activeTextEditor) view?.refreshSoon();
    }),
    vscode.workspace.onDidChangeTextDocument((e) => {
      if (e.contentChanges.length && isAgda(e.document)) view?.edited(e.document.uri);
    }),
    vscode.window.onDidChangeActiveColorTheme(() => {
      styles = undefined;
      void view?.refreshStyles();
    }),
    vscode.window.onDidChangeActiveTextEditor((e) => {
      view?.refreshSoon();
      void decorations?.refresh(e);
    }),
    vscode.workspace.onDidChangeConfiguration((e) => {
      if (e.affectsConfiguration("agda-lsp.server") || e.affectsConfiguration("agda-lsp.agda") || e.affectsConfiguration("agda-lsp.agdaVersion")) void restart();
      if (e.affectsConfiguration("agda-lsp.rewrite") || e.affectsConfiguration("agda-lsp.computeMode") || e.affectsConfiguration("agda-lsp.checkOn")) {
        view?.settingsChanged();
        view?.refreshSoon();
      }
      if (e.affectsConfiguration("workbench.colorTheme") || e.affectsConfiguration("editor.semanticTokenColorCustomizations") || e.affectsConfiguration("editor.tokenColorCustomizations")) void view?.refreshStyles();
      if (e.affectsConfiguration("agda-lsp.decorations")) decorations?.refreshVisible();
    }),
  );
  await lifecycle.chain(start);
  return {
    goals,
    refreshPanel: async () => {
      await view?.refresh();
      return view?.lastShown;
    },
  };
}

export function deactivate(): Promise<void> {
  if (watched) fs.unwatchFile(watched);
  return lifecycle.chain(stop);
}
