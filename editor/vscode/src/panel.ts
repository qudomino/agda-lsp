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
  info?: unknown;
  diagnostics?: { severity: string; message: string; range: Range | null }[];
}

type Message =
  | { kind: "ready" }
  | { kind: "reveal"; id: number }
  | { kind: "rewrite"; value: string }
  | { kind: "command"; name: string }
  | { kind: "open"; file: string; offset: number }
  | { kind: "describe"; id: number; module: string; offset: number };

export function isAgda(document: vscode.TextDocument | undefined): boolean {
  return document?.languageId === "agda" || document?.languageId === "lagda-md";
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
    private readonly rewrite: () => string,
    private readonly setRewrite: (value: string) => Thenable<void>,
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
          void this.refresh();
          break;
        case "reveal":
          void this.reveal(m.id);
          break;
        case "rewrite":
          void this.setRewrite(m.value).then(() => this.refresh());
          break;
        case "command":
          void vscode.commands.executeCommand(`agda-lsp.${m.name}`);
          break;
        case "open":
          void openAt(m.file, m.offset);
          break;
        case "describe":
          void this.describe(m.id, m.module, m.offset);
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

  refreshSoon(): void {
    if (this.timer) clearTimeout(this.timer);
    this.timer = setTimeout(() => void this.refresh(), 100);
  }

  showDisplay(uri: string, display: unknown): void {
    void this.view?.webview.postMessage({ kind: "display", uri, display });
  }

  async refresh(): Promise<void> {
    const editor = vscode.window.activeTextEditor;
    const c = this.client();
    if (!this.view?.visible || !isAgda(editor?.document) || !editor || !c?.isRunning()) return;
    const generation = ++this.generation;
    const textDocument = { uri: c.code2ProtocolConverter.asUri(editor.document.uri) };
    const position = c.code2ProtocolConverter.asPosition(editor.selection.active);
    const rewrite = this.rewrite();
    try {
      const goals = await c.sendRequest<Goals>("agda/goals", { textDocument, position, rewrite });
      const goal = goals.current === null ? null : await c.sendRequest<unknown>("agda/goal", { textDocument, position, rewrite });
      if (generation !== this.generation) return;
      this.shown = { uri: editor.document.uri, goals };
      this.lastShown = { kind: "goals", goals, goal, rewrite, uri: textDocument.uri, file: vscode.workspace.asRelativePath(editor.document.uri) };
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

  private async reveal(id: number): Promise<void> {
    const c = this.client();
    const goal = this.shown?.goals.goals.find((g) => g.id === id);
    if (!c || !this.shown || !goal) return;
    const range = c.protocol2CodeConverter.asRange(goal.range);
    const column = vscode.window.visibleTextEditors.find((e) => e.document.uri.toString() === this.shown?.uri.toString())?.viewColumn;
    await vscode.window.showTextDocument(this.shown.uri, { selection: new vscode.Range(range.start, range.start), viewColumn: column });
  }
}

async function openAt(file: string, offset: number): Promise<void> {
  const document = await vscode.workspace.openTextDocument(vscode.Uri.file(file));
  const text = document.getText();
  let index = 0;
  let codePoints = 1;
  while (index < text.length && codePoints < offset) {
    index += text.startsWith("\r\n", index) ? 2 : text.codePointAt(index)! > 0xffff ? 2 : 1;
    codePoints++;
  }
  const position = document.positionAt(index);
  const editor = vscode.window.visibleTextEditors.find((e) => e.document.uri.toString() === document.uri.toString());
  await vscode.window.showTextDocument(document, { selection: new vscode.Range(position, position), viewColumn: editor?.viewColumn });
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
