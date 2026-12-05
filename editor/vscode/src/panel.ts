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

  constructor(
    private readonly client: () => LanguageClient | undefined,
    private readonly rewrite: () => string,
    private readonly setRewrite: (value: string) => Thenable<void>,
  ) {}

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
    view.webview.options = { enableScripts: true };
    view.webview.html = page();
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

  showDisplay(display: unknown): void {
    void this.view?.webview.postMessage({ kind: "display", display });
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
      const goals = await c.sendRequest<Goals>("agda/goals", { textDocument, position });
      const goal = goals.current === null ? null : await c.sendRequest<unknown>("agda/goal", { textDocument, position, rewrite });
      if (generation !== this.generation) return;
      this.shown = { uri: editor.document.uri, goals };
      void this.view.webview.postMessage({ kind: "goals", goals, goal, rewrite, file: vscode.workspace.asRelativePath(editor.document.uri) });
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
    index += text.codePointAt(index)! > 0xffff ? 2 : 1;
    codePoints++;
  }
  const position = document.positionAt(index);
  const editor = vscode.window.visibleTextEditors.find((e) => e.document.uri.toString() === document.uri.toString());
  await vscode.window.showTextDocument(document, { selection: new vscode.Range(position, position), viewColumn: editor?.viewColumn });
}

function page(): string {
  const nonce = Array.from({ length: 32 }, () => Math.floor(Math.random() * 36).toString(36)).join("");
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'nonce-${nonce}';">
<style>
  body { font-family: var(--vscode-font-family); font-size: var(--vscode-font-size); color: var(--vscode-foreground); padding: 0 8px 12px; }
  pre, li { font-family: var(--vscode-editor-font-family); font-size: var(--vscode-editor-font-size); }
  pre { margin: 4px 0 10px; white-space: pre-wrap; overflow-wrap: anywhere; }
  header { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin: 6px 0; }
  h3 { font-size: 0.85em; text-transform: uppercase; letter-spacing: 0.04em; color: var(--vscode-descriptionForeground); margin: 14px 0 4px; font-weight: 600; }
  select { background: var(--vscode-dropdown-background); color: var(--vscode-dropdown-foreground); border: 1px solid var(--vscode-dropdown-border); }
  .status { color: var(--vscode-descriptionForeground); }
  .status.error { color: var(--vscode-errorForeground); }
  .empty, .dim { color: var(--vscode-descriptionForeground); }
  ul { list-style: none; padding: 0; margin: 0; }
  li { padding: 2px 4px; border-radius: 3px; white-space: pre-wrap; overflow-wrap: anywhere; }
  li.goal { cursor: pointer; }
  li.goal:hover { background: var(--vscode-list-hoverBackground); }
  li.current { background: var(--vscode-list-inactiveSelectionBackground); }
  .hole { color: var(--vscode-editorWarning-foreground); }
  .warning { color: var(--vscode-editorWarning-foreground); }
  .error { color: var(--vscode-errorForeground); }
  .heading { display: block; font-family: var(--vscode-font-family); font-size: 0.8em; text-transform: uppercase; letter-spacing: 0.04em; color: var(--vscode-descriptionForeground); margin: 8px 0 2px; border-top: 1px solid var(--vscode-panel-border); padding-top: 6px; }
  .name { cursor: pointer; }
  .name:hover { text-decoration: underline; }
  .actions { display: flex; flex-wrap: wrap; gap: 4px; margin: 4px 0; }
  button { background: var(--vscode-button-secondaryBackground); color: var(--vscode-button-secondaryForeground); border: none; padding: 2px 8px; border-radius: 2px; cursor: pointer; font-size: 0.9em; }
  button:hover { background: var(--vscode-button-secondaryHoverBackground); }
  #tooltip { position: fixed; z-index: 10; display: none; max-width: 90%; padding: 4px 8px; background: var(--vscode-editorHoverWidget-background); color: var(--vscode-editorHoverWidget-foreground); border: 1px solid var(--vscode-editorHoverWidget-border); font-family: var(--vscode-editor-font-family); font-size: var(--vscode-editor-font-size); white-space: pre-wrap; pointer-events: none; }
</style>
</head>
<body>
<header><span id="status" class="status"></span><select id="rewrite" title="Normalisation">
  <option value="AsIs">As is</option><option value="Instantiated">Instantiated</option><option value="HeadNormal">Head normal</option><option value="Simplified">Simplified</option><option value="Normalised">Normalised</option>
</select></header>
<h3>Goal</h3>
<div id="goal"><p class="empty">The cursor is not in a goal.</p></div>
<div class="actions" id="actions"></div>
<h3>Goals</h3>
<ul id="goals"></ul>
<div id="problems"></div>
<h3 id="outputTitle" hidden>Output</h3>
<div id="output"></div>
<div id="tooltip"></div>
<script nonce="${nonce}">
  const vscode = acquireVsCodeApi();
  const rewrite = document.getElementById("rewrite");
  const tooltip = document.getElementById("tooltip");
  rewrite.addEventListener("change", () => vscode.postMessage({ kind: "rewrite", value: rewrite.value }));
  const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);
  const pre = (s, cls) => '<pre' + (cls ? ' class="' + cls + '"' : "") + ">" + esc(s) + "</pre>";
  const goalActions = [["give", "Give"], ["refine", "Refine"], ["makeCase", "Case split"], ["auto", "Auto"], ["elaborateGive", "Elaborate"], ["compute", "Normalise"], ["infer", "Infer"], ["helperFunction", "Helper"]];
  let styles = {};
  let names = [];
  let lastGoals, lastDisplay;

  function styleOf(seg) {
    const mods = seg.modifiers || [];
    const s = mods.map((m) => styles[seg.type + "." + m]).find((x) => x) || styles[seg.type];
    if (!s) return "";
    return (s.colour ? "color:" + s.colour + ";" : "") + (s.italic ? "font-style:italic;" : "") + (s.bold ? "font-weight:bold;" : "");
  }

  function segments(segs) {
    let afterHeading = false;
    return (segs || []).map((seg) => {
      if (seg.role === "heading") { afterHeading = true; return '<span class="heading">' + esc(seg.text) + "</span>"; }
      if (afterHeading) { afterHeading = false; seg = { ...seg, text: seg.text.replace(/^\\n/, "") }; }
      if (seg.role === "label") return '<span class="dim">' + esc(seg.text) + "</span>";
      const style = seg.type ? styleOf(seg) : "";
      if (seg.definition) {
        const id = names.push(seg.definition) - 1;
        return '<span class="name" data-name="' + id + '" style="' + style + '">' + esc(seg.text) + "</span>";
      }
      return style ? '<span style="' + style + '">' + esc(seg.text) + "</span>" : esc(seg.text);
    }).join("");
  }

  function text(v) {
    if (v === null || v === undefined) return "";
    if (typeof v === "string") return v;
    if (Array.isArray(v)) return v.map(text).filter((x) => x).join("\\n");
    if (typeof v === "object" && "message" in v) return text(v.message);
    return JSON.stringify(v);
  }

  function response(r) {
    if (r.rendered) return "<pre>" + segments(r.rendered.segments) + "</pre>";
    if (r.kind === "RunningInfo") return pre(r.message, "dim");
    if (r.kind === "Mimer") return pre(r.solution ? "Solution: " + r.solution : "No solution found.");
    return pre(text(r.info || r));
  }

  function display(d) {
    lastDisplay = d;
    const title = document.getElementById("outputTitle");
    const out = document.getElementById("output");
    title.hidden = false;
    if (d.kind === "Failure") { title.textContent = "Output"; out.innerHTML = pre(d.message, "error"); return; }
    if (d.kind === "Loaded") { title.textContent = "Output"; out.innerHTML = pre(d.loaded ? "Checked." : "The document has errors.", d.loaded ? "dim" : "error"); return; }
    const rendered = (d.responses || []).find((r) => r.rendered);
    title.textContent = (rendered && rendered.rendered.title) || d.command || "Output";
    const parts = (d.responses || []).map(response).filter((x) => x);
    out.innerHTML = parts.length ? parts.join("") : pre(d.edited ? "Done." : "Agda had nothing to show.", "dim");
  }

  function render(data) {
    lastGoals = data;
    const { goals, goal } = data;
    rewrite.value = data.rewrite;
    const status = document.getElementById("status");
    status.textContent = data.file + (goals.checking ? " · checking…" : goals.loaded ? " · checked" : " · has errors");
    status.className = "status" + (!goals.loaded && !goals.checking ? " error" : "");

    const goalBox = document.getElementById("goal");
    const actions = document.getElementById("actions");
    actions.innerHTML = "";
    if (goal && goal.responses) {
      goalBox.innerHTML = '<pre class="hole">?' + goal.goal + "</pre>" + (goal.responses.map(response).join("") || '<p class="empty">Nothing to show.</p>');
      for (const [name, label] of goalActions) {
        const b = document.createElement("button");
        b.textContent = label;
        b.addEventListener("click", () => vscode.postMessage({ kind: "command", name }));
        actions.appendChild(b);
      }
    } else if (goal && goal.error) {
      goalBox.innerHTML = pre(goal.error, "error");
    } else {
      goalBox.innerHTML = '<p class="empty">' + (goals.goals.length ? "The cursor is not in a goal." : "No goals.") + "</p>";
    }

    const list = document.getElementById("goals");
    list.innerHTML = goals.goals.length ? "" : '<li class="empty">None.</li>';
    const rendered = goals.info && goals.info.rendered;
    if (rendered && goals.goals.length) {
      const item = document.createElement("li");
      item.innerHTML = segments(rendered.segments);
      list.appendChild(item);
      for (const g of goals.goals) {
        const jump = document.createElement("li");
        jump.className = "goal" + (g.id === goals.current ? " current" : "");
        jump.innerHTML = '<span class="hole">?' + g.id + '</span> <span class="dim">line ' + (g.range.start.line + 1) + "</span>";
        jump.addEventListener("click", () => vscode.postMessage({ kind: "reveal", id: g.id }));
        list.appendChild(jump);
      }
    } else {
      for (const g of goals.goals) {
        const item = document.createElement("li");
        item.className = "goal" + (g.id === goals.current ? " current" : "");
        item.innerHTML = '<span class="hole">?' + g.id + "</span> : " + esc(g.type);
        item.addEventListener("click", () => vscode.postMessage({ kind: "reveal", id: g.id }));
        list.appendChild(item);
      }
    }

    const diags = goals.diagnostics || [];
    document.getElementById("problems").innerHTML = diags.length
      ? "<h3>Errors and warnings</h3>" + diags.map((d) => pre((d.range ? (d.range.start.line + 1) + ":" + (d.range.start.character + 1) + " " : "") + d.message, d.severity === "SevError" ? "error" : "warning")).join("")
      : "";
  }

  document.addEventListener("click", (e) => {
    const el = e.target.closest && e.target.closest(".name");
    if (!el) return;
    const d = names[Number(el.dataset.name)];
    if (d) vscode.postMessage({ kind: "open", file: d.file, offset: d.offset });
  });
  let hovered;
  document.addEventListener("mouseover", (e) => {
    const el = e.target.closest && e.target.closest(".name");
    if (!el || el === hovered) return;
    hovered = el;
    const d = names[Number(el.dataset.name)];
    if (!d) return;
    const rect = el.getBoundingClientRect();
    tooltip.style.left = Math.max(4, rect.left) + "px";
    tooltip.style.top = rect.bottom + 4 + "px";
    tooltip.dataset.for = el.dataset.name;
    tooltip.textContent = "…";
    tooltip.style.display = "block";
    vscode.postMessage({ kind: "describe", id: Number(el.dataset.name), module: d.module, offset: d.offset });
  });
  document.addEventListener("mouseout", (e) => {
    const el = e.target.closest && e.target.closest(".name");
    if (el && el === hovered && !el.contains(e.relatedTarget)) { hovered = undefined; tooltip.style.display = "none"; }
  });

  window.addEventListener("message", ({ data }) => {
    if (data.kind === "styles") {
      styles = data.styles || {};
      names = [];
      if (lastGoals) render(lastGoals);
      if (lastDisplay) display(lastDisplay);
    }
    if (data.kind === "goals") { names = []; render(data); if (lastDisplay) display(lastDisplay); }
    if (data.kind === "display") display(data.display);
    if (data.kind === "description" && tooltip.dataset.for === String(data.id)) {
      tooltip.textContent = data.info ? data.info.name + " : " + data.info.type + "\\n" + data.info.kind : "No information.";
    }
  });
  vscode.postMessage({ kind: "ready" });
</script>
</body>
</html>`;
}
