import * as vscode from "vscode";
import { LanguageClient, Range } from "vscode-languageclient/node";

import { isAgda } from "./panel";

interface Decoration {
  kind: string;
  range: Range;
}

const background = (colour: string): vscode.DecorationRenderOptions => ({ backgroundColor: colour, borderRadius: "2px" });

const styles: Record<string, vscode.DecorationRenderOptions> = {
  Hole: { backgroundColor: "rgba(80, 200, 120, 0.16)", border: "1px solid rgba(80, 200, 120, 0.45)", borderRadius: "3px" },
  UnsolvedMeta: background("rgba(255, 215, 0, 0.28)"),
  UnsolvedConstraint: background("rgba(255, 215, 0, 0.28)"),
  TerminationProblem: background("rgba(255, 160, 122, 0.35)"),
  PositivityProblem: background("rgba(205, 133, 63, 0.35)"),
  CoverageProblem: background("rgba(245, 222, 179, 0.35)"),
  MissingDefinition: background("rgba(255, 140, 0, 0.30)"),
  ConfluenceProblem: background("rgba(255, 105, 180, 0.30)"),
  InstanceProblem: background("rgba(186, 85, 211, 0.30)"),
  CosmeticProblem: { textDecoration: "underline dotted rgba(160, 160, 160, 0.8)" },
  CatchallClause: background("rgba(160, 160, 160, 0.07)"),
  Deadcode: { opacity: "0.5", backgroundColor: "rgba(128, 128, 128, 0.18)" },
  ShadowingInTelescope: { opacity: "0.6", backgroundColor: "rgba(128, 128, 128, 0.18)" },
  DottedPattern: { opacity: "0.75" },
};

export class Decorations implements vscode.Disposable {
  private readonly types = new Map<string, vscode.TextEditorDecorationType>();
  private readonly generations = new WeakMap<vscode.TextEditor, number>();

  constructor(private readonly client: () => LanguageClient | undefined) {
    for (const [kind, style] of Object.entries(styles)) this.types.set(kind, vscode.window.createTextEditorDecorationType(style));
  }

  async refresh(editor: vscode.TextEditor | undefined = vscode.window.activeTextEditor): Promise<void> {
    const c = this.client();
    if (!editor || !isAgda(editor.document) || !c?.isRunning()) return;
    const generation = (this.generations.get(editor) ?? 0) + 1;
    this.generations.set(editor, generation);
    let found: Decoration[];
    try {
      found = await c.sendRequest<Decoration[]>("agda/decorations", { textDocument: { uri: c.code2ProtocolConverter.asUri(editor.document.uri) } });
    } catch {
      return;
    }
    if (generation !== this.generations.get(editor)) return;
    const byKind = new Map<string, vscode.Range[]>();
    for (const d of found) {
      const ranges = byKind.get(d.kind) ?? [];
      ranges.push(c.protocol2CodeConverter.asRange(d.range));
      byKind.set(d.kind, ranges);
    }
    const hidden = vscode.workspace.getConfiguration("agda-lsp").get<string[]>("decorations.hidden", []);
    for (const [kind, type] of this.types) editor.setDecorations(type, hidden.includes(kind) ? [] : (byKind.get(kind) ?? []));
  }

  refreshVisible(): void {
    for (const editor of vscode.window.visibleTextEditors) void this.refresh(editor);
  }

  dispose(): void {
    for (const type of this.types.values()) type.dispose();
  }
}
