export interface TokenColorRule {
  scope?: string | string[];
  settings: { foreground?: string; fontStyle?: string };
}

export type SemanticRuleValue = string | { foreground?: string; italic?: boolean; bold?: boolean };

export interface ThemeFile {
  include?: string;
  tokenColors?: TokenColorRule[];
  semanticTokenColors?: Record<string, SemanticRuleValue>;
}

type Plist = string | Plist[] | { [key: string]: Plist };

/** Reads an XML property list, as in TextMate's .tmTheme files. */
export function parsePlist(xml: string): Plist | undefined {
  const tokens = [...xml.matchAll(/<(\/?)(dict|array|key|string|integer|real|true|false)(\s*\/)?>|([^<]+)/g)];
  let i = 0;
  const unescape = (s: string) => s.replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, "&");
  const textUntil = (tag: string): string => {
    let text = "";
    while (i < tokens.length && !(tokens[i][1] === "/" && tokens[i][2] === tag)) text += tokens[i++][4] ?? "";
    i++;
    return unescape(text);
  };
  const value = (): Plist | undefined => {
    while (i < tokens.length && tokens[i][4] !== undefined) i++;
    const token = tokens[i++];
    if (!token) return undefined;
    const [, closing, tag, selfClosing] = token;
    if (closing) return undefined;
    if (selfClosing) return tag === "dict" ? {} : tag === "array" ? [] : tag;
    switch (tag) {
      case "dict": {
        const dict: { [key: string]: Plist } = {};
        for (;;) {
          while (i < tokens.length && tokens[i][4] !== undefined) i++;
          const next = tokens[i];
          if (!next || (next[1] === "/" && next[2] === "dict")) {
            i++;
            return dict;
          }
          i++;
          if (next[2] !== "key") return dict;
          const key = textUntil("key");
          const v = value();
          if (v !== undefined) dict[key] = v;
        }
      }
      case "array": {
        const items: Plist[] = [];
        for (;;) {
          while (i < tokens.length && tokens[i][4] !== undefined) i++;
          const next = tokens[i];
          if (!next || (next[1] === "/" && next[2] === "array")) {
            i++;
            return items;
          }
          const v = value();
          if (v !== undefined) items.push(v);
        }
      }
      default:
        return textUntil(tag);
    }
  };
  while (i < tokens.length && !(tokens[i][1] !== "/" && (tokens[i][2] === "dict" || tokens[i][2] === "array"))) i++;
  return value();
}

/** A .tmTheme file's token colours. */
export function themeFromPlist(xml: string): ThemeFile {
  const root = parsePlist(xml);
  const settings = root && !Array.isArray(root) && typeof root === "object" ? root.settings : undefined;
  if (!Array.isArray(settings)) return {};
  const tokenColors: TokenColorRule[] = [];
  for (const entry of settings) {
    if (!entry || Array.isArray(entry) || typeof entry !== "object") continue;
    const scope = typeof entry.scope === "string" ? entry.scope : undefined;
    const s = entry.settings;
    if (!scope || !s || Array.isArray(s) || typeof s !== "object") continue;
    tokenColors.push({
      scope,
      settings: { foreground: typeof s.foreground === "string" ? s.foreground : undefined, fontStyle: typeof s.fontStyle === "string" ? s.fontStyle : undefined },
    });
  }
  return { tokenColors };
}

function themeMatches(selector: string, theme: string): boolean {
  const pattern = new RegExp(`^${selector.replace(/[.+?^${}()|\\]/g, "\\$&").replace(/\*/g, ".*")}$`);
  return pattern.test(theme);
}

/**
 * The parts of a colour customisation setting that apply to a theme: its
 * top level, then each "[Theme name]" section (which may use * wildcards and
 * list several themes) that names the theme.
 */
export function customisationsFor<T extends object>(setting: Record<string, unknown> | undefined, theme: string): T[] {
  if (!setting) return [];
  const sections = Object.entries(setting)
    .filter(([key]) => key.startsWith("["))
    .filter(([key]) => [...key.matchAll(/\[([^\]]+)\]/g)].some((m) => themeMatches(m[1], theme)))
    .map(([, value]) => value as T);
  return [setting as T, ...sections];
}
