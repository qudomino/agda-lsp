import { execFile } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

export interface Agda {
  id: string;
  label: string;
  dataDir?: string;
}

export interface Server {
  command: string;
  env: Record<string, string>;
  label: string;
  versionFile?: string;
}

export type Resolution = { kind: "server"; server: Server } | { kind: "missing"; id: string; label: string };

export interface Settings {
  serverPath: string;
  agdaVersion: string;
  agda: string;
  env: Record<string, string>;
  versionFile?: string;
}

export const versionFileName = ".agda-version";

export function expandHome(file: string): string {
  return file === "~" || file.startsWith("~/") ? path.join(os.homedir(), file.slice(1)) : file;
}

export function ancestors(dir: string): string[] {
  const dirs = [path.resolve(dir)];
  while (path.dirname(dirs[dirs.length - 1]) !== dirs[dirs.length - 1]) dirs.push(path.dirname(dirs[dirs.length - 1]));
  return dirs;
}

export function findVersionFile(dir: string): { file: string; id: string } | undefined {
  for (const candidate of ancestors(dir)) {
    const file = path.join(candidate, versionFileName);
    let text: string;
    try {
      text = fs.readFileSync(file, "utf8");
    } catch {
      continue;
    }
    const version = text.split(/\r?\n/).map((l) => l.trim()).find((l) => l);
    if (!version) throw new Error(`${file} is empty; write an Agda version or commit in it, such as 2.9.0`);
    return { file, id: idOf(version) };
  }
  return undefined;
}

export function output(command: string, args: string[]): Promise<string> {
  return new Promise((resolve, reject) =>
    execFile(command, args, { timeout: 60000 }, (error, stdout) => (error ? reject(error) : resolve(stdout.toString()))),
  );
}

export function idOf(version: string): string {
  const commit = /-([0-9a-f]{7,})(-dirty)?$/.exec(version);
  return commit ? commit[1].slice(0, 7) : version;
}

export async function describeAgda(executable: string): Promise<Agda> {
  const version = /Agda version (\S+)/.exec(await output(executable, ["--version"]))?.[1];
  if (!version) throw new Error(`${executable} --version does not say which Agda it is`);
  const dataDir = (await output(executable, ["--print-agda-data-dir"]).catch(() => "")).trim();
  return { id: idOf(version), label: version, dataDir: dataDir || undefined };
}

function onPath(command: string): string | undefined {
  if (path.isAbsolute(command)) return fs.existsSync(command) ? command : undefined;
  for (const dir of (process.env.PATH ?? "").split(path.delimiter)) {
    const candidate = path.join(dir, command);
    if (fs.existsSync(candidate)) return candidate;
  }
  return undefined;
}

export function serverDirectories(serverPath: string): string[] {
  const dirs = [path.join(os.homedir(), ".local", "bin")];
  const resolved = onPath(serverPath);
  if (resolved) dirs.unshift(path.dirname(resolved));
  return [...new Set(dirs)];
}

export function installedServers(serverPath: string): { id: string; path: string }[] {
  const found = new Map<string, string>();
  for (const dir of serverDirectories(serverPath)) {
    let entries: string[] = [];
    try {
      entries = fs.readdirSync(dir);
    } catch {
      continue;
    }
    for (const entry of entries) {
      const m = /^agda-lsp-(.+)$/.exec(entry);
      if (m && !found.has(m[1])) found.set(m[1], path.join(dir, entry));
    }
  }
  return [...found].map(([id, p]) => ({ id, path: p })).sort((a, b) => a.id.localeCompare(b.id));
}

/**
 * The installed servers, each once: names that lead to the same file (a
 * release's server is also linked under the commit of its git tag) are
 * listed as aliases of the release's name; releases come first, newest first.
 */
export function distinctServers(servers: { id: string; path: string }[]): { id: string; path: string; aliases: string[] }[] {
  const groups = new Map<string, { id: string; path: string }[]>();
  for (const s of servers) {
    let real = s.path;
    try {
      real = fs.realpathSync(s.path);
    } catch {
      real = s.path;
    }
    groups.set(real, [...(groups.get(real) ?? []), s]);
  }
  const isRelease = (id: string) => /^\d+\.\d+/.test(id);
  return [...groups.values()]
    .map((group) => {
      const named = group.find((s) => isRelease(s.id)) ?? group[0];
      return { id: named.id, path: named.path, aliases: group.filter((s) => s !== named).map((s) => s.id) };
    })
    .sort((a, b) => (isRelease(a.id) === isRelease(b.id) ? b.id.localeCompare(a.id, undefined, { numeric: true }) : isRelease(a.id) ? -1 : 1));
}

function serverFor(serverPath: string, id: string): string | undefined {
  return installedServers(serverPath).find((s) => s.id === id)?.path;
}

/**
 * The agda executable whose Agda the server should match. agdaVersion corrects
 * the commit that agda reports when both are set in the same place; set in a
 * more specific place (a workspace over the user's settings), it chooses a
 * server on its own, and that agda's data directory belongs to another Agda.
 */
export function matchedAgda(s: { agdaVersion: string; versionScope: number; agda: string; agdaScope: number }): string {
  return s.agdaVersion && s.versionScope > s.agdaScope ? "" : s.agda;
}

export async function resolve(settings: Settings): Promise<Resolution> {
  const env = { ...settings.env };
  if (settings.versionFile) {
    const id = settings.agdaVersion;
    const agda = settings.agda ? await describeAgda(settings.agda).catch(() => undefined) : undefined;
    const matching = agda?.id === id ? agda : undefined;
    const label = matching?.label ?? id;
    const command = serverFor(settings.serverPath, id);
    if (!command) return { kind: "missing", id, label };
    if (matching?.dataDir && !env.Agda_datadir) env.Agda_datadir = matching.dataDir;
    return { kind: "server", server: { command, env, label, versionFile: settings.versionFile } };
  }
  if (settings.agda) {
    const agda = await describeAgda(settings.agda);
    const id = settings.agdaVersion || agda.id;
    const label = settings.agdaVersion ? `${agda.label.replace(/-[0-9a-f]{7,}(-dirty)?$/, "")}-${settings.agdaVersion}` : agda.label;
    const command = serverFor(settings.serverPath, id);
    if (!command) return { kind: "missing", id, label };
    if (agda.dataDir && !env.Agda_datadir) env.Agda_datadir = agda.dataDir;
    return { kind: "server", server: { command, env, label } };
  }
  if (settings.agdaVersion) {
    const command = serverFor(settings.serverPath, settings.agdaVersion);
    if (!command) return { kind: "missing", id: settings.agdaVersion, label: settings.agdaVersion };
    return { kind: "server", server: { command, env, label: settings.agdaVersion } };
  }
  const command = onPath(settings.serverPath) ?? settings.serverPath;
  const label = await output(command, ["--agda", "--version"])
    .then((o) => /Agda version (\S+)/.exec(o)?.[1] ?? "")
    .catch(() => "");
  return { kind: "server", server: { command, env, label } };
}
