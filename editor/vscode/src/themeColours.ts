import * as fs from "node:fs/promises";
import * as path from "node:path";
import * as vscode from "vscode";

interface TokenColorRule {
  scope?: string | string[];
  settings: { foreground?: string; fontStyle?: string };
}

type SemanticRuleValue = string | { foreground?: string; italic?: boolean; bold?: boolean };

interface ThemeFile {
  include?: string;
  tokenColors?: TokenColorRule[];
  semanticTokenColors?: Record<string, SemanticRuleValue>;
}

export interface Style {
  colour?: string;
  italic?: boolean;
  bold?: boolean;
}

const fallbackScopes: Record<string, string[]> = {
  namespace: ["entity.name.namespace"],
  type: ["entity.name.type", "support.type"],
  struct: ["entity.name.type.struct", "entity.name.type"],
  typeParameter: ["entity.name.type.parameter"],
  parameter: ["variable.parameter"],
  variable: ["variable.other.readwrite", "entity.name.variable", "variable"],
  property: ["variable.other.property", "variable.other"],
  enumMember: ["variable.other.enummember", "constant.other"],
  function: ["entity.name.function", "support.function"],
  macro: ["entity.name.function.preprocessor"],
  keyword: ["keyword.control", "keyword"],
  comment: ["comment"],
  string: ["string"],
  number: ["constant.numeric"],
  operator: ["keyword.operator"],
  decorator: ["entity.name.function.decorator", "meta.decorator"],
};

export const selectors = [
  ...Object.keys(fallbackScopes),
  "function.postulate",
  "function.primitive",
  "type.primitive",
  "enumMember.coinductive",
  "variable.generalizable",
];

function stripJSONC(text: string): string {
  let out = "";
  let i = 0;
  while (i < text.length) {
    const c = text[i];
    if (c === '"') {
      out += c;
      i++;
      while (i < text.length) {
        const d = text[i];
        out += d;
        i++;
        if (d === "\\" && i < text.length) {
          out += text[i];
          i++;
          continue;
        }
        if (d === '"') break;
      }
      continue;
    }
    if (c === "/" && text[i + 1] === "/") {
      while (i < text.length && text[i] !== "\n") i++;
      continue;
    }
    if (c === "/" && text[i + 1] === "*") {
      i += 2;
      while (i < text.length && !(text[i] === "*" && text[i + 1] === "/")) i++;
      i += 2;
      continue;
    }
    out += c;
    i++;
  }
  return out.replace(/,(\s*[}\]])/g, "$1");
}

async function themeChain(extensionUri: vscode.Uri, relative: string): Promise<ThemeFile[]> {
  const file = JSON.parse(stripJSONC(await fs.readFile(vscode.Uri.joinPath(extensionUri, relative).fsPath, "utf8"))) as ThemeFile;
  if (!file.include) return [file];
  return [...(await themeChain(extensionUri, path.join(path.dirname(relative), file.include))), file];
}

async function activeTheme(): Promise<{ tokenColors: TokenColorRule[]; semantic: Record<string, SemanticRuleValue> }> {
  const config = vscode.workspace.getConfiguration();
  const name = config.get<string>("workbench.colorTheme", "");
  const preferred = vscode.window.activeColorTheme.kind === vscode.ColorThemeKind.Light ? config.get<string>("workbench.preferredLightColorTheme") : config.get<string>("workbench.preferredDarkColorTheme");
  const themeName = config.get<boolean>("window.autoDetectColorScheme") && preferred ? preferred : name;
  for (const extension of vscode.extensions.all) {
    const themes = (extension.packageJSON?.contributes?.themes ?? []) as { id?: string; label?: string; path: string }[];
    const match = themes.find((t) => t.id === themeName || t.label === themeName);
    if (!match) continue;
    const chain = await themeChain(extension.extensionUri, match.path).catch(() => []);
    const tokenColors = chain.flatMap((t) => t.tokenColors ?? []);
    const semantic = Object.assign({}, ...chain.map((t) => t.semanticTokenColors ?? {}));
    const customSemantic = config.get<{ rules?: Record<string, SemanticRuleValue> }>("editor.semanticTokenColorCustomizations")?.rules ?? {};
    const customTokens = config.get<{ textMateRules?: TokenColorRule[] }>("editor.tokenColorCustomizations")?.textMateRules ?? [];
    return { tokenColors: [...tokenColors, ...customTokens], semantic: { ...semantic, ...customSemantic } };
  }
  return { tokenColors: [], semantic: {} };
}

function semanticStyle(rules: Record<string, SemanticRuleValue>, selector: string): Style | undefined {
  const [type, modifier] = selector.split(".");
  const plain = modifier ? [selector, `*.${modifier}`] : [type];
  const keys = [...plain.map((k) => `${k}:agda`), ...plain];
  for (const key of keys) {
    const value = rules[key];
    if (typeof value === "string") return { colour: value };
    if (value && typeof value === "object") return { colour: value.foreground, italic: value.italic, bold: value.bold };
  }
  return undefined;
}

function textMateStyle(rules: TokenColorRule[], scopes: string[]): Style | undefined {
  for (const target of scopes) {
    let best: { length: number; rule: TokenColorRule } | undefined;
    for (const rule of rules) {
      const ruleScopes = Array.isArray(rule.scope) ? rule.scope : rule.scope ? rule.scope.split(",") : [];
      for (const raw of ruleScopes) {
        const s = raw.trim();
        if ((s === target || target.startsWith(s + ".")) && (!best || s.length >= best.length) && rule.settings.foreground) best = { length: s.length, rule };
      }
    }
    if (best) {
      const fontStyle = best.rule.settings.fontStyle ?? "";
      return { colour: best.rule.settings.foreground, italic: fontStyle.includes("italic"), bold: fontStyle.includes("bold") };
    }
  }
  return undefined;
}

function modifierScopes(selector: string): string[] {
  for (const extension of vscode.extensions.all) {
    const entries = (extension.packageJSON?.contributes?.semanticTokenScopes ?? []) as { language?: string; scopes: Record<string, string[]> }[];
    for (const entry of entries) if (entry.language === "agda" && entry.scopes[selector]) return entry.scopes[selector];
  }
  return [];
}

export async function agdaStyles(): Promise<Record<string, Style>> {
  const { tokenColors, semantic } = await activeTheme();
  const styles: Record<string, Style> = {};
  for (const selector of selectors) {
    const type = selector.split(".")[0];
    const style =
      semanticStyle(semantic, selector) ??
      (selector.includes(".") ? textMateStyle(tokenColors, modifierScopes(selector)) : undefined) ??
      semanticStyle(semantic, type) ??
      textMateStyle(tokenColors, fallbackScopes[type] ?? []);
    if (style) styles[selector] = style;
  }
  return styles;
}
