export {};

interface Position {
  line: number;
  character: number;
}

interface Range {
  start: Position;
  end: Position;
}

interface Definition {
  file: string;
  offset: number;
  module: string;
}

interface Segment {
  text: string;
  type?: string;
  modifiers?: string[];
  role?: "heading" | "label";
  definition?: Definition;
}

interface Rendered {
  title: string;
  segments: Segment[];
}

interface AgdaResponse {
  kind: string;
  rendered?: Rendered;
  message?: string;
  solution?: string;
  info?: unknown;
}

interface Goal {
  id: number;
  range: Range;
  type: string;
}

interface Goals {
  goals: Goal[];
  current: number | null;
  loaded: boolean;
  checking: boolean;
  info?: { rendered?: Rendered };
  diagnostics?: { severity: string; message: string; range: Range | null }[];
}

interface GoalDetails {
  goal: number;
  responses?: AgdaResponse[];
  error?: string;
}

type Display =
  | { kind: "Failure"; message: string }
  | { kind: "Loaded"; loaded: boolean }
  | { kind: "Responses"; command: string; responses: AgdaResponse[]; edited: boolean };

interface Style {
  colour?: string;
  italic?: boolean;
  bold?: boolean;
}

type Incoming =
  | { kind: "styles"; styles: Record<string, Style> }
  | { kind: "goals"; goals: Goals; goal: GoalDetails | null; rewrite: string; file: string }
  | { kind: "display"; display: Display }
  | { kind: "description"; id: number; info: { name: string; type: string; kind: string } | null };

type Outgoing =
  | { kind: "ready" }
  | { kind: "reveal"; id: number }
  | { kind: "rewrite"; value: string }
  | { kind: "command"; name: string }
  | { kind: "open"; file: string; offset: number }
  | { kind: "describe"; id: number; module: string; offset: number };

declare function acquireVsCodeApi(): { postMessage(message: Outgoing): void };

const vscode = acquireVsCodeApi();
const element = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const rewrite = element<HTMLSelectElement>("rewrite");
const tooltip = element<HTMLDivElement>("tooltip");

const goalActions: [string, string][] = [
  ["give", "Give"],
  ["refine", "Refine"],
  ["makeCase", "Case split"],
  ["auto", "Auto"],
  ["elaborateGive", "Elaborate"],
  ["compute", "Normalise"],
  ["infer", "Infer"],
  ["helperFunction", "Helper"],
];

let styles: Record<string, Style> = {};
let names: Definition[] = [];
let lastGoals: Extract<Incoming, { kind: "goals" }> | undefined;
let lastDisplay: Display | undefined;
let hovered: HTMLElement | undefined;

const escape = (s: unknown) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c] ?? c);
const pre = (s: unknown, cls?: string) => `<pre${cls ? ` class="${cls}"` : ""}>${escape(s)}</pre>`;

function styleOf(segment: Segment): string {
  if (!segment.type) return "";
  const style = (segment.modifiers ?? []).map((m) => styles[`${segment.type}.${m}`]).find((s) => s) ?? styles[segment.type];
  if (!style) return "";
  return (style.colour ? `color:${style.colour};` : "") + (style.italic ? "font-style:italic;" : "") + (style.bold ? "font-weight:bold;" : "");
}

function segments(segs: Segment[]): string {
  let afterHeading = false;
  return segs
    .map((segment) => {
      if (segment.role === "heading") {
        afterHeading = true;
        return `<span class="heading">${escape(segment.text)}</span>`;
      }
      const text = afterHeading ? segment.text.replace(/^\n/, "") : segment.text;
      afterHeading = false;
      if (segment.role === "label") return `<span class="dim">${escape(text)}</span>`;
      const style = styleOf(segment);
      if (segment.definition) {
        const id = names.push(segment.definition) - 1;
        return `<span class="name" data-name="${id}" style="${style}">${escape(text)}</span>`;
      }
      return style ? `<span style="${style}">${escape(text)}</span>` : escape(text);
    })
    .join("");
}

function plain(v: unknown): string {
  if (v === null || v === undefined) return "";
  if (typeof v === "string") return v;
  if (Array.isArray(v)) return v.map(plain).filter((x) => x).join("\n");
  if (typeof v === "object" && "message" in v) return plain((v as { message: unknown }).message);
  return JSON.stringify(v);
}

function response(r: AgdaResponse): string {
  if (r.rendered) return `<pre>${segments(r.rendered.segments)}</pre>`;
  if (r.kind === "RunningInfo") return pre(r.message, "dim");
  if (r.kind === "Mimer") return pre(r.solution ? `Solution: ${r.solution}` : "No solution found.");
  return pre(plain(r.info ?? r));
}

function showDisplay(d: Display): void {
  lastDisplay = d;
  const title = element("outputTitle");
  const out = element("output");
  title.hidden = false;
  switch (d.kind) {
    case "Failure":
      title.textContent = "Output";
      out.innerHTML = pre(d.message, "error");
      return;
    case "Loaded":
      title.textContent = "Output";
      out.innerHTML = pre(d.loaded ? "Checked." : "The document has errors.", d.loaded ? "dim" : "error");
      return;
    case "Responses": {
      const rendered = d.responses.find((r) => r.rendered);
      title.textContent = rendered?.rendered?.title ?? d.command ?? "Output";
      const parts = d.responses.map(response).filter((x) => x);
      out.innerHTML = parts.length ? parts.join("") : pre(d.edited ? "Done." : "Agda had nothing to show.", "dim");
    }
  }
}

function goalItem(g: Goal, current: number | null, inner: string): HTMLLIElement {
  const item = document.createElement("li");
  item.className = `goal${g.id === current ? " current" : ""}`;
  item.innerHTML = inner;
  item.addEventListener("click", () => vscode.postMessage({ kind: "reveal", id: g.id }));
  return item;
}

function render(data: Extract<Incoming, { kind: "goals" }>): void {
  lastGoals = data;
  const { goals, goal } = data;
  rewrite.value = data.rewrite;
  const status = element("status");
  status.textContent = data.file + (goals.checking ? " · checking…" : goals.loaded ? " · checked" : " · has errors");
  status.className = `status${!goals.loaded && !goals.checking ? " error" : ""}`;

  const goalBox = element("goal");
  const actions = element("actions");
  actions.innerHTML = "";
  if (goal?.responses) {
    goalBox.innerHTML = `<pre class="hole">?${goal.goal}</pre>` + (goal.responses.map(response).join("") || '<p class="empty">Nothing to show.</p>');
    for (const [name, label] of goalActions) {
      const button = document.createElement("button");
      button.textContent = label;
      button.addEventListener("click", () => vscode.postMessage({ kind: "command", name }));
      actions.appendChild(button);
    }
  } else if (goal?.error) {
    goalBox.innerHTML = pre(goal.error, "error");
  } else {
    goalBox.innerHTML = `<p class="empty">${goals.goals.length ? "The cursor is not in a goal." : "No goals."}</p>`;
  }

  const list = element("goals");
  list.innerHTML = goals.goals.length ? "" : '<li class="empty">None.</li>';
  const all = goals.info?.rendered;
  if (all && goals.goals.length) {
    const item = document.createElement("li");
    item.innerHTML = segments(all.segments);
    list.appendChild(item);
    for (const g of goals.goals) list.appendChild(goalItem(g, goals.current, `<span class="hole">?${g.id}</span> <span class="dim">line ${g.range.start.line + 1}</span>`));
  } else {
    for (const g of goals.goals) list.appendChild(goalItem(g, goals.current, `<span class="hole">?${g.id}</span> : ${escape(g.type)}`));
  }

  const diagnostics = goals.diagnostics ?? [];
  element("problems").innerHTML = diagnostics.length
    ? "<h3>Errors and warnings</h3>" +
      diagnostics
        .map((d) => pre((d.range ? `${d.range.start.line + 1}:${d.range.start.character + 1} ` : "") + d.message, d.severity === "SevError" ? "error" : "warning"))
        .join("")
    : "";
}

function nameAt(target: EventTarget | null): HTMLElement | undefined {
  return target instanceof Element ? ((target.closest(".name") as HTMLElement | null) ?? undefined) : undefined;
}

rewrite.addEventListener("change", () => vscode.postMessage({ kind: "rewrite", value: rewrite.value }));

document.addEventListener("click", (e) => {
  const d = names[Number(nameAt(e.target)?.dataset.name)];
  if (d) vscode.postMessage({ kind: "open", file: d.file, offset: d.offset });
});

document.addEventListener("mouseover", (e) => {
  const el = nameAt(e.target);
  if (!el || el === hovered) return;
  hovered = el;
  const d = names[Number(el.dataset.name)];
  if (!d) return;
  const rect = el.getBoundingClientRect();
  tooltip.style.left = `${Math.max(4, rect.left)}px`;
  tooltip.style.top = `${rect.bottom + 4}px`;
  tooltip.dataset.for = el.dataset.name;
  tooltip.textContent = "…";
  tooltip.style.display = "block";
  vscode.postMessage({ kind: "describe", id: Number(el.dataset.name), module: d.module, offset: d.offset });
});

document.addEventListener("mouseout", (e) => {
  const el = nameAt(e.target);
  if (el && el === hovered && !(e.relatedTarget instanceof Node && el.contains(e.relatedTarget))) {
    hovered = undefined;
    tooltip.style.display = "none";
  }
});

window.addEventListener("message", ({ data }: MessageEvent<Incoming>) => {
  switch (data.kind) {
    case "styles":
      styles = data.styles;
      names = [];
      if (lastGoals) render(lastGoals);
      if (lastDisplay) showDisplay(lastDisplay);
      break;
    case "goals":
      names = [];
      render(data);
      if (lastDisplay) showDisplay(lastDisplay);
      break;
    case "display":
      showDisplay(data.display);
      break;
    case "description":
      if (tooltip.dataset.for === String(data.id)) tooltip.textContent = data.info ? `${data.info.name} : ${data.info.type}\n${data.info.kind}` : "No information.";
      break;
  }
});

vscode.postMessage({ kind: "ready" });
