import type * as vscode from "vscode";

const separator = " : ";

export function shortenGoalType(hint: vscode.InlayHint, length: number): vscode.InlayHint {
  if (typeof hint.label === "string" || hint.label.length < 2) return hint;
  const [number, typed, ...rest] = hint.label;
  if (!typed.value.startsWith(separator)) return hint;
  const type = typed.value.slice(separator.length);
  if (length <= 0) hint.label = [number, ...rest];
  else if ([...type].length > length) typed.value = separator + [...type].slice(0, Math.max(1, length - 1)).join("") + "…";
  return hint;
}
