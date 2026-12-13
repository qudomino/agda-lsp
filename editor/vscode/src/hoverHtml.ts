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

const spaced = (line: string, lineStart: boolean) => line.replace(lineStart ? /^ +| {2,}/g : / {2,}/g, (run) => "&nbsp;".repeat(run.length));

type Link = (definition: Definition) => string;

function segmentsHtml(segments: HoverSegment[], palette: Record<string, SegmentStyle>, inMarkdown: boolean, link?: Link): string {
  const styleOf = (segment: HoverSegment) =>
    segment.type ? ((segment.modifiers ?? []).map((m) => palette[`${segment.type}.${m}`]).find((x) => x) ?? palette[segment.type]) : undefined;
  let lineStart = true;
  const code = segments
    .map((segment) => {
      const lines = segment.text.split("\n");
      let text = lines.map((line, i) => spaced(inMarkdown ? markdownLiteral(html(line)) : html(line), lineStart || i > 0)).join("<br>");
      lineStart = lines.length > 1 ? lines[lines.length - 1].trim() === "" : lineStart && segment.text.trim() === "";
      const style = styleOf(segment);
      if (style?.colour && /^#[0-9a-fA-F]{3,8}$/.test(style.colour)) text = `<span style="color:${style.colour};">${text}</span>`;
      if (style?.bold) text = `<b>${text}</b>`;
      if (style?.italic) text = `<i>${text}</i>`;
      if (segment.definition && link)
        text = inMarkdown ? `[${text}](${link(segment.definition)} "Go to definition")` : `<a href="${html(link(segment.definition))}" title="Go to definition">${text}</a>`;
      return text;
    })
    .join("");
  return `<code>${code}</code>`;
}

/** Agda code as Markdown with inline HTML: each segment in its theme style, its text taken literally. */
export function codeHtml(segments: HoverSegment[], palette: Record<string, SegmentStyle>, link?: Link): string {
  return segmentsHtml(segments, palette, true, link);
}

/** Rows of Agda code as an HTML table, whose cells Markdown leaves as they are. */
export function rowsHtml(rows: HoverSegment[][][], palette: Record<string, SegmentStyle>, link?: Link): string {
  const cells = rows.map((row) => `<tr>${row.map((cell) => `<td>${segmentsHtml(cell, palette, false, link)}</td>`).join("")}</tr>`);
  return `<table>${cells.join("")}</table>`;
}
