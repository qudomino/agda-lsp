export interface Definition {
  file: string;
  offset: number;
  module: string;
}

export interface HoverSegment {
  text: string;
  type?: string;
  modifiers?: string[];
  definition?: Definition;
}

export interface SegmentStyle {
  colour?: string;
  italic?: boolean;
  bold?: boolean;
}

const html = (s: string) => s.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c] ?? c);

const markdownLiteral = (s: string) => s.replace(/[\\`*_{}[\]()#+\-.!|~]/g, "\\$&");

/**
 * Agda code as Markdown with inline HTML: each segment in its theme style, its text taken literally, and a
 * segment naming a definition as a link to the address that `link` gives it.
 */
export function codeHtml(segments: HoverSegment[], palette: Record<string, SegmentStyle>, link?: (definition: Definition) => string): string {
  const styleOf = (segment: HoverSegment) =>
    segment.type ? ((segment.modifiers ?? []).map((m) => palette[`${segment.type}.${m}`]).find((x) => x) ?? palette[segment.type]) : undefined;
  const code = segments
    .map((segment) => {
      let text = segment.text
        .split("\n")
        .map((line) => markdownLiteral(html(line)))
        .join("<br>");
      const style = styleOf(segment);
      if (style?.colour && /^#[0-9a-fA-F]{3,8}$/.test(style.colour)) text = `<span style="color:${style.colour};">${text}</span>`;
      if (style?.bold) text = `<b>${text}</b>`;
      if (style?.italic) text = `<i>${text}</i>`;
      if (segment.definition && link) text = `[${text}](${link(segment.definition)} "Go to definition")`;
      return text;
    })
    .join("");
  return `<code>${code}</code>`;
}
