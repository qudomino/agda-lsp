import * as vscode from "vscode";
import { LanguageClient, Range } from "vscode-languageclient/node";

import { agdaStyles } from "./themeColours";

export interface Goal {
  id: number;
  range: Range;
  type: string;
}

export interface Goals {
  goals: Goal[];
  current: number | null;
  loaded: boolean;
  checking: boolean;
  outdated?: boolean;
  pending?: boolean;
  unchecked?: boolean;
  info?: unknown;
  diagnostics?: { severity: string; message: string; range: Range | null }[];
}

export type Display = { kind: "Failure" | "Loaded" } | { kind: "Responses"; version: number; edited: boolean };

export type Printing = Record<string, boolean>;

export const printingOptions = [
  { name: "show-implicit", label: "Implicit arguments", byDefault: false },
  { name: "show-irrelevant", label: "Irrelevant arguments", byDefault: false },
  { name: "show-identity-substitutions", label: "All arguments of metavariables", byDefault: false },
  { name: "print-pattern-synonyms", label: "Pattern synonyms, unexpanded", byDefault: true },
  { name: "postfix-projections", label: "Projections after their argument", byDefault: true },
];

export interface PanelSettings {
  rewrite: string;
  computeMode: string;
  printing: Printing;
  onLoad: boolean;
}

export interface SettingSetters {
  rewrite(value: string): Thenable<void>;
  computeMode(value: string): Thenable<void>;
  printing(option: string, on: boolean): Thenable<void>;
}

type Message =
  | { kind: "ready" }
  | { kind: "reveal"; id: number }
  | { kind: "rewrite"; value: string }
  | { kind: "computeMode"; value: string }
  | { kind: "printing"; option: string; value: boolean }
  | { kind: "open"; file: string; module: string; offset: number }
  | { kind: "describe"; id: number; module: string; offset: number }
  | { kind: "select"; range: Range }
  | { kind: "goto"; place: { file: string; line: number; column: number; endLine: number; endColumn: number } };

export const agdaLanguages = ["agda", "lagda-md", "lagda-tex", "lagda-rst", "lagda-org", "lagda-typ", "lagda-tree"];

export function isAgda(document: vscode.TextDocument | undefined): boolean {
  return document !== undefined && agdaLanguages.includes(document.languageId);
}

export async function openDefinition(c: LanguageClient, from: vscode.Uri, definition: { file: string; module: string; offset: number }): Promise<void> {
  const location = await c
    .sendRequest<{ uri: string; range: Range } | null>("agda/location", { uri: c.code2ProtocolConverter.asUri(from), ...definition })
    .catch(() => null);
  if (!location) return;
  const uri = c.protocol2CodeConverter.asUri(location.uri);
  const range = c.protocol2CodeConverter.asRange(location.range);
  const editor = vscode.window.visibleTextEditors.find((e) => e.document.uri.toString() === uri.toString());
  await vscode.window.showTextDocument(uri, { selection: new vscode.Range(range.start, range.start), viewColumn: editor?.viewColumn });
}

export class GoalView implements vscode.WebviewViewProvider {
  static readonly id = "agda-lsp.goals";

  private view: vscode.WebviewView | undefined;
  private shown: { uri: vscode.Uri; goals: Goals } | undefined;
  private timer: NodeJS.Timeout | undefined;
  private generation = 0;
  private progress = new Map<string, { version: number; lines: string[] }>();
  lastShown: unknown;

  constructor(
    private readonly extensionUri: vscode.Uri,
    private readonly client: () => LanguageClient | undefined,
    private readonly settings: () => PanelSettings,
    private readonly set: SettingSetters,
  ) {}

  get visible(): boolean {
    return this.view?.visible ?? false;
  }

  progressed(p: { uri: string; version: number; message?: string; done?: boolean }): void {
    const key = vscode.Uri.parse(p.uri).toString();
    const previous = this.progress.get(key);
    if (p.done) {
      if (previous && previous.version !== p.version) return;
      this.progress.delete(key);
      void this.view?.webview.postMessage({ kind: "progress", uri: key, lines: [] });
      return;
    }
    if (p.message === undefined) return;
    const lines = previous?.version === p.version ? [...previous.lines, p.message].slice(-200) : [p.message];
    this.progress.set(key, { version: p.version, lines });
    void this.view?.webview.postMessage({ kind: "progress", uri: key, lines });
  }

  show(focus: boolean): void {
    if (this.view) {
      if (!this.view.visible) this.view.show(!focus);
      return;
    }
    const editor = vscode.window.activeTextEditor;
    void vscode.commands.executeCommand(`${GoalView.id}.focus`).then(() => {
      if (!focus && editor) void vscode.window.showTextDocument(editor.document, editor.viewColumn);
    });
  }

  resolveWebviewView(view: vscode.WebviewView): void {
    this.view = view;
    view.webview.options = { enableScripts: true, localResourceRoots: [this.extensionUri] };
    view.webview.html = page(view.webview, this.extensionUri);
    view.webview.onDidReceiveMessage((m: Message) => {
      switch (m.kind) {
        case "ready":
          void this.refreshStyles();
          this.settingsChanged();
          void this.refresh();
          break;
        case "reveal":
          void this.reveal(m.id);
          break;
        case "rewrite":
          void this.set.rewrite(m.value);
          break;
        case "computeMode":
          void this.set.computeMode(m.value);
          break;
        case "printing":
          void this.set.printing(m.option, m.value);
          break;
        case "open":
          void this.open(m.file, m.module, m.offset);
          break;
        case "describe":
          void this.describe(m.id, m.module, m.offset);
          break;
        case "select":
          void this.select(m.range);
          break;
        case "goto":
          void this.goto(m.place);
          break;
      }
    });
    view.onDidChangeVisibility(() => void this.refresh());
    view.onDidDispose(() => (this.view = undefined));
  }

  async refreshStyles(): Promise<void> {
    if (!this.view) return;
    void this.view.webview.postMessage({ kind: "styles", styles: await agdaStyles() });
  }

  settingsChanged(): void {
    const settings = this.settings();
    const printing = printingOptions.map((o) => ({ name: o.name, label: o.label, on: settings.printing[o.name] }));
    void this.view?.webview.postMessage({ kind: "settings", settings: { ...settings, printing } });
  }

  refreshSoon(): void {
    if (this.timer) clearTimeout(this.timer);
    this.timer = setTimeout(() => void this.refresh(), 100);
  }

  checked(uri: string): void {
    void this.view?.webview.postMessage({ kind: "checked", uri: vscode.Uri.parse(uri).toString() });
  }

  showDisplay(uri: string, display: Display): void {
    const version = vscode.workspace.textDocuments.find((d) => d.uri.toString() === uri)?.version;
    const outdated = display.kind === "Responses" && !display.edited && version !== undefined && version > display.version;
    void this.view?.webview.postMessage({ kind: "display", uri, display, outdated });
  }

  edited(uri: vscode.Uri): void {
    void this.view?.webview.postMessage({ kind: "edited", uri: uri.toString() });
  }

  dismissError(): void {
    void this.view?.webview.postMessage({ kind: "dismissError" });
  }

  async refresh(): Promise<void> {
    const editor = vscode.window.activeTextEditor;
    const c = this.client();
    if (!this.view?.visible || !isAgda(editor?.document) || !editor) return;
    const generation = ++this.generation;
    const uri = editor.document.uri.toString();
    const file = vscode.workspace.asRelativePath(editor.document.uri);
    if ((this.lastShown as { uri?: string } | undefined)?.uri !== uri) {
      const pending: Goals = { goals: [], current: null, loaded: false, checking: true, pending: true };
      this.lastShown = { kind: "goals", goals: pending, goal: null, uri, file };
      void this.view.webview.postMessage(this.lastShown);
      void this.view.webview.postMessage({ kind: "progress", uri, lines: this.progress.get(uri)?.lines ?? [] });
    }
    if (!c?.isRunning()) return;
    const textDocument = { uri: c.code2ProtocolConverter.asUri(editor.document.uri) };
    const position = c.code2ProtocolConverter.asPosition(editor.selection.active);
    const rewrite = this.settings().rewrite;
    try {
      const goals = await c.sendRequest<Goals>("agda/goals", { textDocument, position, rewrite });
      const goal = goals.current === null ? null : await c.sendRequest<unknown>("agda/goal", { textDocument, position, rewrite });
      if (generation !== this.generation) return;
      this.shown = { uri: editor.document.uri, goals };
      this.lastShown = { kind: "goals", goals, goal, uri: textDocument.uri, file };
      void this.view.webview.postMessage(this.lastShown);
      void this.view.webview.postMessage({ kind: "progress", uri: textDocument.uri, lines: this.progress.get(textDocument.uri)?.lines ?? [] });
    } catch {
      return;
    }
  }

  private async describe(id: number, module: string, offset: number): Promise<void> {
    const c = this.client();
    if (!c || !this.shown) return;
    try {
      const info = await c.sendRequest<{ name: string; type: string; kind: string } | null>("agda/name", { uri: c.code2ProtocolConverter.asUri(this.shown.uri), module, offset });
      void this.view?.webview.postMessage({ kind: "description", id, info });
    } catch {
      return;
    }
  }

  private async open(file: string, module: string, offset: number): Promise<void> {
    const c = this.client();
    if (!c || !this.shown) return;
    await openDefinition(c, this.shown.uri, { file, module, offset });
  }

  private async select(range: Range): Promise<void> {
    const c = this.client();
    if (!c || !this.shown) return;
    await this.showIn(this.shown.uri, c.protocol2CodeConverter.asRange(range));
  }

  private async goto(place: { file: string; line: number; column: number; endLine: number; endColumn: number }): Promise<void> {
    const uri = vscode.Uri.file(place.file);
    const document = await vscode.workspace.openTextDocument(uri).then(
      (d) => d,
      () => undefined,
    );
    if (!document) return;
    const at = (line: number, column: number) => {
      const l = Math.min(Math.max(line - 1, 0), document.lineCount - 1);
      const units = [...document.lineAt(l).text].slice(0, Math.max(column - 1, 0)).join("").length;
      return new vscode.Position(l, units);
    };
    await this.showIn(uri, new vscode.Range(at(place.line, place.column), at(place.endLine, place.endColumn)));
  }

  private async showIn(uri: vscode.Uri, range: vscode.Range): Promise<void> {
    const column = vscode.window.visibleTextEditors.find((e) => e.document.uri.toString() === uri.toString())?.viewColumn;
    const editor = await vscode.window.showTextDocument(uri, { selection: range, viewColumn: column });
    editor.revealRange(range, vscode.TextEditorRevealType.InCenterIfOutsideViewport);
  }

  private async reveal(id: number): Promise<void> {
    const c = this.client();
    const goal = this.shown?.goals.goals.find((g) => g.id === id);
    if (!c || !this.shown || !goal) return;
    const range = c.protocol2CodeConverter.asRange(goal.range);
    const column = vscode.window.visibleTextEditors.find((e) => e.document.uri.toString() === this.shown?.uri.toString())?.viewColumn;
    await vscode.window.showTextDocument(this.shown.uri, { selection: new vscode.Range(range.start, range.start), viewColumn: column });
  }
}


function page(webview: vscode.Webview, extensionUri: vscode.Uri): string {
  const script = webview.asWebviewUri(vscode.Uri.joinPath(extensionUri, "out", "webview", "panel.js"));
  const style = webview.asWebviewUri(vscode.Uri.joinPath(extensionUri, "media", "panel.css"));
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src ${webview.cspSource} 'unsafe-inline'; script-src ${webview.cspSource};">
<link rel="stylesheet" href="${style}">
</head>
<body>
<script type="module" src="${script}"></script>
</body>
</html>`;
}
