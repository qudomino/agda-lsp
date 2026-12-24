import { render } from "preact";
import { useEffect, useReducer } from "preact/hooks";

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
  table?: Segment[][][];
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
  info?: { kind?: string; goalInfo?: { kind?: string } };
}

interface Goal {
  id: number;
  range: Range;
  type: string;
  segments?: Segment[];
}

interface Meta {
  name: string;
  typed: boolean;
  range: Range | null;
  type: string;
  segments?: Segment[];
}

interface Goals {
  goals: Goal[];
  metas?: Meta[];
  current: number | null;
  loaded: boolean;
  checking: boolean;
  outdated?: boolean;
  pending?: boolean;
  unchecked?: boolean;
  info?: { rendered?: Rendered };
  diagnostics?: { severity: string; message: string; range: Range | null }[];
}

interface GoalDetails {
  goal: number;
  responses?: AgdaResponse[];
  pending?: boolean;
  error?: string;
  rewrite?: string;
}

const modeLabels: Record<string, string> = {
  AsIs: "as is",
  Instantiated: "instantiated",
  HeadNormal: "head normal",
  Simplified: "simplified",
  Normalised: "normalised",
  DefaultCompute: "default",
  HeadCompute: "head normal",
  IgnoreAbstract: "ignoring abstract",
  UseShowInstance: "with show instances",
};

function modeLabel(mode: { rewrite?: string; computeMode?: string }): string | undefined {
  const m = mode.rewrite ?? mode.computeMode;
  return m === undefined ? undefined : (modeLabels[m] ?? m);
}

function Mode({ of }: { of: { rewrite?: string; computeMode?: string } }) {
  const label = modeLabel(of);
  return label ? (
    <span class="tag mode" title={of.rewrite ? "Normalisation" : "Compute mode"}>
      {label}
    </span>
  ) : null;
}

function Outdated() {
  return (
    <span class="tag outdated" title="The document has changed since this command ran">
      earlier text
    </span>
  );
}

type Display =
  | { kind: "Failure"; message: string; goal?: number | null }
  | { kind: "Loaded"; loaded: boolean }
  | { kind: "Responses"; command: string; goal?: number | null; responses: AgdaResponse[]; edited: boolean; rewrite?: string; computeMode?: string };

const isGoalDisplay = (r: AgdaResponse) =>
  r.kind === "DisplayInfo" && (r.info?.kind === "Context" || (r.info?.kind === "GoalSpecific" && ["GoalType", "CurrentGoal"].includes(r.info.goalInfo?.kind ?? "")));

function goalDisplay(display: Display | undefined): (Display & { kind: "Responses" }) | undefined {
  if (display?.kind !== "Responses" || display.goal === undefined || display.goal === null) return undefined;
  return display.responses.some(isGoalDisplay) ? display : undefined;
}

function errorOf(display: Display | undefined): { goal: number | null } | undefined {
  if (display?.kind !== "Failure" && !(display?.kind === "Responses" && display.responses.some((r) => r.kind === "DisplayInfo" && r.info?.kind === "Error"))) return undefined;
  return { goal: display.goal ?? null };
}

interface Style {
  colour?: string;
  italic?: boolean;
  bold?: boolean;
}

interface NameInfo {
  name: string;
  type: string;
  kind: string;
}

interface PrintingOption {
  name: string;
  label: string;
  on: boolean;
}

interface Settings {
  rewrite: string;
  computeMode: string;
  printing: PrintingOption[];
  onLoad: boolean;
}

type Incoming =
  | { kind: "styles"; styles: Record<string, Style> }
  | { kind: "settings"; settings: Settings }
  | { kind: "goals"; goals: Goals; goal: GoalDetails | null; uri: string; file: string }
  | { kind: "display"; uri: string; display: Display; outdated: boolean }
  | { kind: "edited"; uri: string }
  | { kind: "dismissError" }
  | { kind: "description"; id: number; info: NameInfo | null }
  | { kind: "progress"; uri: string; lines: string[] }
  | { kind: "checked"; uri: string };

type Outgoing =
  | { kind: "ready" }
  | { kind: "reveal"; id: number }
  | { kind: "rewrite"; value: string }
  | { kind: "computeMode"; value: string }
  | { kind: "printing"; option: string; value: boolean }
  | { kind: "open"; file: string; module: string; offset: number }
  | { kind: "describe"; id: number; module: string; offset: number }
  | { kind: "select"; range: Range }
  | { kind: "goto"; place: Place };

declare function acquireVsCodeApi(): { postMessage(message: Outgoing): void };

const vscode = acquireVsCodeApi();

interface Tooltip {
  id: number;
  left: number;
  top: number;
  info?: NameInfo | null;
}

interface State {
  styles: Record<string, Style>;
  settings?: Settings;
  settingsOpen?: boolean;
  view?: { goals: Goals; goal: GoalDetails | null; uri: string; file: string };
  display?: { uri: string; display: Display; outdated: boolean };
  tooltip?: Tooltip;
  progress?: { uri: string; lines: string[] };
}

type Action = Incoming | { kind: "hover"; tooltip: Tooltip } | { kind: "leave" } | { kind: "dismiss" } | { kind: "toggleSettings" };

let nextTooltip = 0;

const isGoalList = (r: AgdaResponse) => r.kind === "DisplayInfo" && r.info?.kind === "AllGoalsWarnings";

function withoutGoalLists(display: Display): Display | undefined {
  if (display.kind !== "Responses" || !display.edited) return display;
  const responses = display.responses.filter((r) => !isGoalList(r));
  return responses.length ? { ...display, responses } : undefined;
}

function reduce(state: State, action: Action): State {
  switch (action.kind) {
    case "styles":
      return { ...state, styles: action.styles, tooltip: undefined };
    case "settings":
      return { ...state, settings: action.settings };
    case "toggleSettings":
      return { ...state, settingsOpen: !state.settingsOpen };
    case "goals": {
      const shown = goalDisplay(state.display?.display);
      const stale = shown && (state.display?.uri !== action.uri || action.goal?.goal !== shown.goal);
      const error = state.display?.uri === action.uri && !action.goals.pending ? errorOf(state.display.display) : undefined;
      const elsewhere = error && error.goal !== action.goals.current;
      return { ...state, view: action, display: stale || elsewhere ? undefined : state.display, tooltip: undefined };
    }
    case "edited":
      if (state.display?.uri !== action.uri) return state;
      if (errorOf(state.display.display)) return { ...state, display: undefined };
      return state.display.outdated ? state : { ...state, display: { ...state.display, outdated: true } };
    case "dismissError":
      return errorOf(state.display?.display) ? { ...state, display: undefined } : state;
    case "dismiss":
      return { ...state, display: undefined };
    case "display": {
      const display = action.display.kind === "Loaded" ? undefined : withoutGoalLists(action.display);
      return { ...state, display: display && { uri: action.uri, display, outdated: action.outdated }, tooltip: undefined };
    }
    case "checked": {
      const shown = state.display;
      const goalList = shown?.display.kind === "Responses" && shown.display.responses.length > 0 && shown.display.responses.every(isGoalList);
      const stale = shown?.uri === action.uri && (goalList || goalDisplay(shown.display) !== undefined);
      return stale ? { ...state, display: undefined } : state;
    }
    case "progress":
      return { ...state, progress: action.lines.length ? { uri: action.uri, lines: action.lines } : state.progress?.uri === action.uri ? undefined : state.progress };
    case "hover":
      return { ...state, tooltip: action.tooltip };
    case "leave":
      return { ...state, tooltip: undefined };
    case "description":
      return state.tooltip?.id === action.id ? { ...state, tooltip: { ...state.tooltip, info: action.info } } : state;
  }
}


function styleOf(styles: Record<string, Style>, segment: Segment): Record<string, string> {
  if (!segment.type) return {};
  const style = (segment.modifiers ?? []).map((m) => styles[`${segment.type}.${m}`]).find((s) => s) ?? styles[segment.type];
  if (!style) return {};
  return {
    ...(style.colour ? { color: style.colour } : {}),
    ...(style.italic ? { fontStyle: "italic" } : {}),
    ...(style.bold ? { fontWeight: "bold" } : {}),
  };
}

type Dispatch = (action: Action) => void;

interface Place {
  file: string;
  line: number;
  column: number;
  endLine: number;
  endColumn: number;
}

const placePattern = /((?:[A-Za-z]:)?[^\s:()[\]"]+\.(?:agda|lagda(?:\.[A-Za-z]+)?)):(\d+)\.(\d+)(?:-(?:(\d+)\.)?(\d+))?/g;

function places(text: string): (string | { text: string; place: Place })[] {
  const pieces: (string | { text: string; place: Place })[] = [];
  let last = 0;
  for (const m of text.matchAll(placePattern)) {
    const at = m.index ?? 0;
    if (at > last) pieces.push(text.slice(last, at));
    const line = Number(m[2]);
    const column = Number(m[3]);
    const endLine = m[4] ? Number(m[4]) : line;
    const endColumn = m[5] ? Number(m[5]) : column;
    pieces.push({ text: m[0], place: { file: m[1], line, column, endLine, endColumn } });
    last = at + m[0].length;
  }
  if (last < text.length) pieces.push(text.slice(last));
  return pieces;
}

function Linked({ text }: { text: string }) {
  return (
    <>
      {places(text).map((piece, i) =>
        typeof piece === "string" ? (
          piece
        ) : (
          <span key={i} class="link" title="Go to this place" onClick={() => vscode.postMessage({ kind: "goto", place: piece.place })}>
            {piece.text}
          </span>
        ),
      )}
    </>
  );
}

function Segments({ segments, styles, dispatch }: { segments: Segment[]; styles: Record<string, Style>; dispatch: Dispatch }) {
  let afterHeading = false;
  return (
    <>
      {segments.map((segment, i) => {
        if (segment.role === "heading") {
          afterHeading = true;
          return (
            <span key={i} class="heading">
              {segment.text}
            </span>
          );
        }
        if (segment.table) {
          afterHeading = false;
          return (
            <span key={i} class="table">
              {segment.table.flatMap((cells, row) =>
                cells.map((cell, column) => (
                  <span key={`${row}:${column}`} class="cell">
                    <Segments segments={cell} styles={styles} dispatch={dispatch} />
                  </span>
                )),
              )}
            </span>
          );
        }
        const text = afterHeading ? segment.text.replace(/^\n/, "") : segment.text;
        afterHeading = false;
        if (segment.role === "label")
          return (
            <span key={i} class="dim">
              {text}
            </span>
          );
        const definition = segment.definition;
        if (!definition)
          return (
            <span key={i} style={styleOf(styles, segment)}>
              <Linked text={text} />
            </span>
          );
        return (
          <span
            key={i}
            class="name"
            style={styleOf(styles, segment)}
            onClick={() => vscode.postMessage({ kind: "open", file: definition.file, module: definition.module, offset: definition.offset })}
            onMouseEnter={(e) => {
              const rect = (e.currentTarget as HTMLElement).getBoundingClientRect();
              const id = ++nextTooltip;
              dispatch({ kind: "hover", tooltip: { id, left: Math.max(4, rect.left), top: rect.bottom + 4 } });
              vscode.postMessage({ kind: "describe", id, module: definition.module, offset: definition.offset });
            }}
            onMouseLeave={() => dispatch({ kind: "leave" })}
          >
            {text}
          </span>
        );
      })}
    </>
  );
}

function Response({ response, styles, dispatch }: { response: AgdaResponse; styles: Record<string, Style>; dispatch: Dispatch }) {
  if (response.rendered)
    return (
      <pre>
        <Segments segments={response.rendered.segments} styles={styles} dispatch={dispatch} />
      </pre>
    );
  if (response.kind === "RunningInfo")
    return (
      <pre class="dim">
        <Linked text={response.message ?? ""} />
      </pre>
    );
  if (response.kind === "Mimer") return <pre>{response.solution ? `Solution: ${response.solution}` : "No solution found."}</pre>;
  return <pre>{JSON.stringify(response.info ?? response)}</pre>;
}

function withoutGoalLabel(response: AgdaResponse): AgdaResponse {
  const segments = response.rendered?.segments;
  if (!segments || segments[0]?.role !== "label" || segments[0].text !== "Goal:") return response;
  const [, next, ...rest] = segments;
  const trimmed = next && !next.role && !next.table ? [{ ...next, text: next.text.trimStart() }].filter((s) => s.text) : next ? [next] : [];
  return { ...response, rendered: { ...response.rendered!, segments: [...trimmed, ...rest] } };
}

function GoalSection({ view, display, outdated, styles, dispatch }: { view: NonNullable<State["view"]>; display?: Display; outdated: boolean; styles: Record<string, Style>; dispatch: Dispatch }) {
  const { goals, goal } = view;
  if (goal?.error) return <pre class="error">{goal.error}</pre>;
  if (goals.pending || goal?.pending) return <p class="empty">Waiting for Agda…</p>;
  if (goals.unchecked && !goals.checking) return <p class="empty">Not checked yet: load the file (C-c C-l).</p>;
  if (!goal?.responses) return <p class="empty">{goals.goals.length ? "The cursor is not in a goal." : "No goals."}</p>;
  const asked = goalDisplay(display);
  const shown = asked && asked.goal === goal.goal ? asked : goal;
  const responses = (shown.responses ?? []).map(withoutGoalLabel);
  return (
    <>
      <h3>
        Goal <span class="hole">?{goal.goal}</span> <Mode of={shown} /> {shown === asked && outdated ? <Outdated /> : null}
      </h3>
      {responses.length ? (
        responses.map((r, i) => <Response key={i} response={r} styles={styles} dispatch={dispatch} />)
      ) : (
        <p class="empty">Nothing to show.</p>
      )}
    </>
  );
}

function GoalList({ goals, styles, dispatch }: { goals: Goals; styles: Record<string, Style>; dispatch: Dispatch }) {
  const others = goals.goals.filter((g) => g.id !== goals.current);
  if (!others.length) return null;
  return (
    <>
      <h3>{goals.current === null ? "Goals" : "Other goals"}</h3>
      <ul>
        {others.map((g) => (
          <li key={g.id} class="goal" onClick={() => vscode.postMessage({ kind: "reveal", id: g.id })}>
            <span class="hole">?{g.id}</span>
            <span class="dim">:</span>
            <span class="type">{g.segments?.length ? <Segments segments={g.segments} styles={styles} dispatch={dispatch} /> : g.type}</span>
            <span class="line" title={`Line ${g.range.start.line + 1}`}>
              {g.range.start.line + 1}
            </span>
          </li>
        ))}
      </ul>
    </>
  );
}

function MetaList({ goals, styles, dispatch }: { goals: Goals; styles: Record<string, Style>; dispatch: Dispatch }) {
  const metas = goals.metas ?? [];
  if (!metas.length) return null;
  return (
    <>
      <h3>Unsolved metas</h3>
      <ul>
        {metas.map((m, i) => (
          <li key={i} class={`goal meta${m.typed ? "" : " untyped"}`} onClick={() => m.range && vscode.postMessage({ kind: "select", range: m.range })}>
            {m.typed ? <span class="hole">{m.name}</span> : null}
            {m.typed ? <span class="dim">:</span> : null}
            <span class="type">{m.segments?.length ? <Segments segments={m.segments} styles={styles} dispatch={dispatch} /> : m.type}</span>
            {m.range ? (
              <span class="line" title={`Line ${m.range.start.line + 1}`}>
                {m.range.start.line + 1}
              </span>
            ) : null}
          </li>
        ))}
      </ul>
    </>
  );
}

function Problems({ goals }: { goals: Goals }) {
  const diagnostics = (goals.diagnostics ?? []).filter(
    (d, i, all) => all.findIndex((e) => e.severity === d.severity && e.message === d.message && JSON.stringify(e.range) === JSON.stringify(d.range)) === i,
  );
  if (!diagnostics.length) return null;
  return (
    <>
      <h3>Errors and warnings</h3>
      {diagnostics.map((d, i) => (
        <pre key={i} class={`problem ${d.severity === "SevError" ? "error" : "warning"}`} title={d.severity === "SevError" ? "Error" : "Warning"}>
          {d.range ? (
            <span class="place link" title="Go to this place" onClick={() => d.range && vscode.postMessage({ kind: "select", range: d.range })}>
              {`${d.range.start.line + 1}:${d.range.start.character + 1}`}
            </span>
          ) : null}
          <Linked text={d.message} />
        </pre>
      ))}
    </>
  );
}

function Output({ display, outdated, styles, dispatch }: { display: Display; outdated: boolean; styles: Record<string, Style>; dispatch: Dispatch }) {
  if (goalDisplay(display)) return null;
  const close = (
    <button class="close" title="Close" onClick={() => dispatch({ kind: "dismiss" })}>
      ×
    </button>
  );
  switch (display.kind) {
    case "Failure":
      return (
        <>
          <h3>Output {close}</h3>
          <pre class="error">{display.message}</pre>
        </>
      );
    case "Loaded":
      return (
        <>
          <h3>Output {close}</h3>
          <pre class={display.loaded ? "dim" : "error"}>{display.loaded ? "Checked." : "The document has errors."}</pre>
        </>
      );
    case "Responses": {
      const title = display.responses.find((r) => r.rendered)?.rendered?.title ?? display.command;
      return (
        <>
          <h3>
            {title} <Mode of={display} /> {outdated ? <Outdated /> : null} {close}
          </h3>
          {display.responses.length ? (
            display.responses.map((r, i) => <Response key={i} response={r} styles={styles} dispatch={dispatch} />)
          ) : (
            <pre class="dim">{display.edited ? "Done." : "Agda had nothing to show."}</pre>
          )}
        </>
      );
    }
  }
}

const rewriteChoices = ["AsIs", "Instantiated", "HeadNormal", "Simplified", "Normalised"];
const computeChoices = ["DefaultCompute", "HeadCompute", "IgnoreAbstract", "UseShowInstance"];

const capitalised = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);

function Choice({ label, value, choices, onChange }: { label: string; value: string; choices: string[]; onChange: (value: string) => void }) {
  return (
    <label class="choice">
      <span>{label}</span>
      <select value={value} onChange={(e) => onChange((e.currentTarget as HTMLSelectElement).value)}>
        {choices.map((c) => (
          <option key={c} value={c}>
            {capitalised(modeLabels[c] ?? c)}
          </option>
        ))}
      </select>
    </label>
  );
}

function SettingsSection({ settings }: { settings: Settings }) {
  return (
    <section class="settings">
      <Choice label="Normalisation" value={settings.rewrite} choices={rewriteChoices} onChange={(value) => vscode.postMessage({ kind: "rewrite", value })} />
      <Choice label="Compute mode" value={settings.computeMode} choices={computeChoices} onChange={(value) => vscode.postMessage({ kind: "computeMode", value })} />
      <h4>Show</h4>
      {settings.printing.map((o) => (
        <label key={o.name} class="option" title={`--${o.name}`}>
          <input type="checkbox" checked={o.on} onChange={(e) => vscode.postMessage({ kind: "printing", option: o.name, value: (e.currentTarget as HTMLInputElement).checked })} />
          {o.label}
        </label>
      ))}
      <p class="dim">
        {settings.onLoad
          ? "These apply to this workspace. Implicit and irrelevant arguments are shown or hidden at once, the other options from the next load; options in a file or in agda-lsp.agdaArgs take precedence."
          : "These apply to this workspace. Changing what is shown checks the open documents again; options in a file or in agda-lsp.agdaArgs take precedence."}
      </p>
    </section>
  );
}

const settingsIcon = (
  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.2" aria-hidden="true">
    <path d="M2 4h12M2 8h12M2 12h12" />
    <circle cx="5" cy="4" r="1.6" fill="var(--vscode-sideBar-background)" />
    <circle cx="11" cy="8" r="1.6" fill="var(--vscode-sideBar-background)" />
    <circle cx="7" cy="12" r="1.6" fill="var(--vscode-sideBar-background)" />
  </svg>
);

function Panel() {
  const [state, dispatch] = useReducer(reduce, { styles: {} });

  useEffect(() => {
    const listener = ({ data }: MessageEvent<Incoming>) => dispatch(data);
    window.addEventListener("message", listener);
    vscode.postMessage({ kind: "ready" });
    return () => window.removeEventListener("message", listener);
  }, []);

  const view = state.view;
  return (
    <>
      <header>
        {view ? (
          <>
            <span class="file" title={view.file}>
              {view.file.split("/").pop()}
            </span>
            <span
              class={`tag${!view.goals.loaded && !view.goals.checking && !view.goals.outdated ? " error" : ""}`}
              title={view.goals.outdated && !view.goals.unchecked ? "Not checked since the last change" : undefined}
            >
              {view.goals.checking ? "checking" : view.goals.unchecked ? "not checked" : view.goals.outdated ? "changed" : view.goals.loaded ? "checked" : "has errors"}
            </span>
          </>
        ) : null}
        <button class={`settings-toggle${state.settingsOpen ? " open" : ""}`} title="Display settings" aria-expanded={state.settingsOpen ? "true" : "false"} onClick={() => dispatch({ kind: "toggleSettings" })}>
          {settingsIcon}
        </button>
      </header>
      {state.settingsOpen && state.settings ? <SettingsSection settings={state.settings} /> : null}
      {state.progress && state.progress.uri === view?.uri ? (
        <>
          <h3>Checking</h3>
          <pre class="progress dim">{state.progress.lines.slice(-12).join("\n")}</pre>
        </>
      ) : null}
      {view ? (
        <GoalSection view={view} display={state.display?.uri === view.uri ? state.display.display : undefined} outdated={state.display?.outdated ?? false} styles={state.styles} dispatch={dispatch} />
      ) : (
        <p class="empty">No Agda file.</p>
      )}
      {view ? <GoalList goals={view.goals} styles={state.styles} dispatch={dispatch} /> : null}
      {view ? <MetaList goals={view.goals} styles={state.styles} dispatch={dispatch} /> : null}
      {view ? <Problems goals={view.goals} /> : null}
      {state.display && state.display.uri === view?.uri ? <Output display={state.display.display} outdated={state.display.outdated} styles={state.styles} dispatch={dispatch} /> : null}
      {state.tooltip ? (
        <div class="tooltip" style={{ left: `${state.tooltip.left}px`, top: `${state.tooltip.top}px` }}>
          {state.tooltip.info === undefined ? "…" : state.tooltip.info ? `${state.tooltip.info.name} : ${state.tooltip.info.type}\n${state.tooltip.info.kind}` : "No information."}
        </div>
      ) : null}
    </>
  );
}

render(<Panel />, document.body);
