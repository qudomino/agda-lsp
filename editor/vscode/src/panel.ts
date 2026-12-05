import * as vscode from "vscode";
import { LanguageClient, Range } from "vscode-languageclient/node";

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

type Message = { kind: "reveal"; id: number } | { kind: "ready" } | { kind: "rewrite"; value: string } | { kind: "command"; name: string };

export class GoalView implements vscode.WebviewViewProvider {
  static readonly id = "agda-lsp.goals";

  private view: vscode.WebviewView | undefined;
  private shown: { uri: vscode.Uri; goals: Goals } | undefined;
  private timer: NodeJS.Timeout | undefined;
  private generation = 0;

  constructor(private readonly client: () => LanguageClient | undefined) {}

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
          void this.refresh();
          break;
        case "reveal":
          void this.reveal(m.id);
          break;
        case "rewrite":
          void vscode.workspace.getConfiguration("agda-lsp").update("rewrite", m.value, vscode.ConfigurationTarget.Global);
          break;
        case "command":
          void vscode.commands.executeCommand(`agda-lsp.${m.name}`);
          break;
      }
    });
    view.onDidChangeVisibility(() => void this.refresh());
    view.onDidDispose(() => (this.view = undefined));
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
    if (!this.view?.visible || editor?.document.languageId !== "agda" || !c?.isRunning()) return;
    const generation = ++this.generation;
    const textDocument = { uri: c.code2ProtocolConverter.asUri(editor.document.uri) };
    const position = c.code2ProtocolConverter.asPosition(editor.selection.active);
    const rewrite = vscode.workspace.getConfiguration("agda-lsp").get<string>("rewrite", "Simplified");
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

  private async reveal(id: number): Promise<void> {
    const c = this.client();
    const goal = this.shown?.goals.goals.find((g) => g.id === id);
    if (!c || !this.shown || !goal) return;
    const range = c.protocol2CodeConverter.asRange(goal.range);
    const column = vscode.window.visibleTextEditors.find((e) => e.document.uri.toString() === this.shown?.uri.toString())?.viewColumn;
    await vscode.window.showTextDocument(this.shown.uri, { selection: new vscode.Range(range.start, range.start), viewColumn: column });
  }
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
  pre, .code, li { font-family: var(--vscode-editor-font-family); font-size: var(--vscode-editor-font-size); }
  pre { margin: 4px 0 10px; white-space: pre-wrap; overflow-wrap: anywhere; }
  header { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin: 6px 0; }
  h3 { font-size: 0.85em; text-transform: uppercase; letter-spacing: 0.04em; color: var(--vscode-descriptionForeground); margin: 14px 0 4px; font-weight: 600; }
  select { background: var(--vscode-dropdown-background); color: var(--vscode-dropdown-foreground); border: 1px solid var(--vscode-dropdown-border); }
  .status { color: var(--vscode-descriptionForeground); }
  .status.error { color: var(--vscode-errorForeground); }
  .empty { color: var(--vscode-descriptionForeground); }
  ul { list-style: none; padding: 0; margin: 0; }
  li { padding: 2px 4px; border-radius: 3px; white-space: pre-wrap; overflow-wrap: anywhere; }
  li.goal { cursor: pointer; }
  li.goal:hover { background: var(--vscode-list-hoverBackground); }
  li.current { background: var(--vscode-list-inactiveSelectionBackground); }
  .hole { color: var(--vscode-editorWarning-foreground); }
  .name { color: var(--vscode-symbolIcon-variableForeground, var(--vscode-foreground)); }
  .dim { color: var(--vscode-descriptionForeground); }
  .sep { border-top: 1px solid var(--vscode-panel-border); margin: 4px 0; }
  .warning { color: var(--vscode-editorWarning-foreground); }
  .error { color: var(--vscode-errorForeground); }
  .actions { display: flex; flex-wrap: wrap; gap: 4px; margin: 4px 0; }
  button { background: var(--vscode-button-secondaryBackground); color: var(--vscode-button-secondaryForeground); border: none; padding: 2px 8px; border-radius: 2px; cursor: pointer; font-size: 0.9em; }
  button:hover { background: var(--vscode-button-secondaryHoverBackground); }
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
<div id="metas"></div>
<div id="problems"></div>
<h3 id="outputTitle" hidden>Output</h3>
<div id="output"></div>
<script nonce="${nonce}">
  const vscode = acquireVsCodeApi();
  const rewrite = document.getElementById("rewrite");
  rewrite.addEventListener("change", () => vscode.postMessage({ kind: "rewrite", value: rewrite.value }));
  const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);
  const pre = (s, cls) => '<pre' + (cls ? ' class="' + cls + '"' : "") + ">" + esc(s) + "</pre>";
  const goalActions = [["give", "Give"], ["refine", "Refine"], ["makeCase", "Case split"], ["auto", "Auto"], ["elaborateGive", "Elaborate"], ["compute", "Normalise"], ["infer", "Infer"], ["helperFunction", "Helper"]];

  function text(v) {
    if (v === null || v === undefined) return "";
    if (typeof v === "string") return v;
    if (Array.isArray(v)) return v.map(text).filter((x) => x).join("\\n");
    if (typeof v === "object" && "message" in v) return text(v.message);
    return JSON.stringify(v);
  }

  function context(entries) {
    if (!entries || !entries.length) return "";
    return "<ul>" + entries.map((e) => {
      const name = e.reifiedName === e.originalName ? e.originalName : e.originalName + " (" + e.reifiedName + ")";
      return '<li><span class="name">' + esc(name) + '</span> : ' + esc(e.binding) + (e.inScope === "NotInScope" ? ' <span class="dim">(not in scope)</span>' : "") + "</li>";
    }).join("") + "</ul>";
  }

  function goalInfo(info) {
    switch (info.kind) {
      case "GoalType": {
        let out = '<pre><span class="dim">Goal:</span> ' + esc(info.type) + "</pre>";
        const aux = info.typeAux || {};
        if (aux.kind === "GoalAndHave") out += '<pre><span class="dim">Have:</span> ' + esc(aux.expr) + "</pre>";
        if (aux.kind === "GoalAndElaboration") out += '<pre><span class="dim">Elaborates to:</span> ' + esc(aux.term) + "</pre>";
        if (info.boundary && info.boundary.length) out += '<pre><span class="dim">Boundary:</span>\\n' + esc(info.boundary.join("\\n")) + "</pre>";
        out += '<div class="sep"></div>' + context(info.entries);
        if (info.outputForms && info.outputForms.length) out += '<pre class="dim">Constraints:\\n' + esc(info.outputForms.join("\\n")) + "</pre>";
        return out;
      }
      case "CurrentGoal": return '<pre><span class="dim">Goal:</span> ' + esc(info.type) + "</pre>";
      case "InferredType": return '<pre><span class="dim">Type:</span> ' + esc(info.expr) + "</pre>";
      case "NormalForm": return pre(info.expr);
      case "HelperFunction": return pre(info.signature);
      default: return pre(text(info));
    }
  }

  function constraint(c) {
    const obj = (o) => (o && typeof o === "object" ? (o.id !== undefined ? "?" + o.id : o.name ?? JSON.stringify(o)) : String(o));
    switch (c.kind) {
      case "OfType": return obj(c.constraintObj) + " : " + c.type;
      case "JustType": return "Type " + obj(c.constraintObj);
      case "JustSort": return "Sort " + obj(c.constraintObj);
      case "Assign": return obj(c.constraintObj) + " := " + c.value;
      case "TypedAssign": return obj(c.constraintObj) + " := " + c.value + " : " + c.type;
      case "CmpInType": return (c.constraintObjs || []).map(obj).join(" " + c.comparison + " ") + " : " + c.type;
      case "CmpTypes": case "CmpLevels": case "CmpTeles": case "CmpSorts":
        return (c.constraintObjs || []).map(obj).join(" " + c.comparison + " ");
      case "IsEmptyType": return "Is empty: " + c.type;
      case "SizeLtSat": return "Not empty type of sizes: " + c.type;
      case "FindInstanceOF": return "Resolve instance argument " + obj(c.constraintObj) + " : " + c.type;
      case "PostponedCheckFunDef": return "Check definition of " + c.name + " : " + c.type;
      default: return text(c);
    }
  }

  function displayInfo(info) {
    switch (info.kind) {
      case "AllGoalsWarnings": {
        const lines = [...(info.visibleGoals || []), ...(info.invisibleGoals || [])].map(constraint);
        let out = lines.length ? pre(lines.join("\\n")) : '<p class="empty">No goals.</p>';
        if (text(info.warnings)) out += pre(text(info.warnings), "warning");
        if (text(info.errors)) out += pre(text(info.errors), "error");
        return out;
      }
      case "Constraints": return info.constraints && info.constraints.length ? pre(info.constraints.map((f) => constraint(f.constraint || f)).join("\\n")) : '<p class="empty">No constraints.</p>';
      case "Error": return pre(text(info.error) || text(info), "error") + (text(info.warnings) ? pre(text(info.warnings), "warning") : "");
      case "GoalSpecific": return goalInfo(info.goalInfo);
      case "NormalForm": return pre(info.expr);
      case "InferredType": return pre(info.expr);
      case "Context": return context(info.context);
      case "ModuleContents": return pre([...(info.names || []).map((n) => "module " + n), ...(info.contents || []).map((c) => c.name + " : " + c.term)].join("\\n") || "(empty)");
      case "SearchAbout": return pre((info.results || []).map((c) => c.name + " : " + c.term).join("\\n") || "Nothing found for " + info.search + ".");
      case "WhyInScope": return pre(info.message);
      case "Auto": return pre(info.info);
      case "Version": return pre(info.version);
      case "CompilationOk": return pre("Compiled with " + info.backend + "." + (text(info.warnings) ? "\\n" + text(info.warnings) : ""));
      case "Time": return pre(info.time);
      case "IntroNotFound": return pre("No introduction forms found.");
      case "IntroConstructorUnknown": return pre("Don't know which constructor to introduce of " + (info.constructors || []).join(", "));
      default: return pre(text(info));
    }
  }

  function response(r) {
    switch (r.kind) {
      case "DisplayInfo": return displayInfo(r.info);
      case "RunningInfo": return pre(r.message, "dim");
      case "Mimer": return pre(r.solution ? "Solution: " + r.solution : "No solution found.");
      default: return pre(text(r));
    }
  }

  function display(d) {
    const title = document.getElementById("outputTitle");
    const out = document.getElementById("output");
    title.hidden = false;
    if (d.kind === "Failure") { title.textContent = "Output"; out.innerHTML = pre(d.message, "error"); return; }
    if (d.kind === "Loaded") { title.textContent = "Output"; out.innerHTML = pre(d.loaded ? "Checked." : "The document has errors.", d.loaded ? "dim" : "error"); return; }
    title.textContent = d.command || "Output";
    const parts = (d.responses || []).map(response).filter((x) => x);
    out.innerHTML = parts.length ? parts.join("") : pre(d.edited ? "Done." : "Agda had nothing to show.", "dim");
  }

  function render(data) {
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
    for (const g of goals.goals) {
      const item = document.createElement("li");
      item.className = "goal" + (g.id === goals.current ? " current" : "");
      item.title = "line " + (g.range.start.line + 1);
      item.innerHTML = '<span class="hole">?' + g.id + "</span> : " + esc(g.type);
      item.addEventListener("click", () => vscode.postMessage({ kind: "reveal", id: g.id }));
      list.appendChild(item);
    }

    const info = goals.info && goals.info.info;
    const invisible = info && info.invisibleGoals ? info.invisibleGoals.map(constraint) : [];
    document.getElementById("metas").innerHTML = invisible.length ? "<h3>Unsolved metas</h3>" + pre(invisible.join("\\n")) : "";

    const diags = goals.diagnostics || [];
    document.getElementById("problems").innerHTML = diags.length
      ? "<h3>Errors and warnings</h3>" + diags.map((d) => pre((d.range ? (d.range.start.line + 1) + ":" + (d.range.start.character + 1) + " " : "") + d.message, d.severity === "SevError" ? "error" : "warning")).join("")
      : "";
  }

  window.addEventListener("message", ({ data }) => {
    if (data.kind === "goals") render(data);
    if (data.kind === "display") display(data.display);
  });
  vscode.postMessage({ kind: "ready" });
</script>
</body>
</html>`;
}
