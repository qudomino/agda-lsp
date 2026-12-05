export interface Change {
  rangeOffset: number;
  rangeLength: number;
  text: string;
}

export interface Region {
  from: number;
  to: number;
}

export function editedRegion(changes: readonly Change[]): Region | undefined {
  let delta = 0;
  let region: Region | undefined;
  for (const c of [...changes].sort((a, b) => a.rangeOffset - b.rangeOffset)) {
    const start = c.rangeOffset + delta;
    const end = start + c.text.length;
    region = region ? { from: Math.min(region.from, start), to: Math.max(region.to, end) } : { from: start, to: end };
    delta += c.text.length - c.rangeLength;
  }
  return region;
}

export function followRegion(region: Region, changes: readonly Change[]): Region {
  let { from, to } = region;
  for (const c of [...changes].sort((a, b) => b.rangeOffset - a.rangeOffset)) {
    const delta = c.text.length - c.rangeLength;
    if (c.rangeOffset + c.rangeLength <= from) {
      from += delta;
      to += delta;
    } else if (c.rangeOffset < to) {
      to = Math.max(from, to + delta);
    }
  }
  return { from, to };
}

export function firstHoleIn(region: Region, holes: readonly { offset: number; text: string }[]): number | undefined {
  const inside = holes.filter((h) => h.offset >= region.from && h.offset < region.to).sort((a, b) => a.offset - b.offset);
  const first = inside[0];
  if (!first || !first.text.startsWith("{!")) return undefined;
  return first.offset + (first.text.startsWith("{! ") ? 3 : 2);
}
