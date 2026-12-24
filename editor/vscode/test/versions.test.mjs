import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { createRequire } from "node:module";

const { distinctServers, expandHome, findVersionFile, idOf, matchedAgda, resolve } = createRequire(import.meta.url)("../out/versions.js");

assert.equal(idOf("2.9.0-a0fa0bc"), "a0fa0bc");
assert.equal(idOf("2.9.0"), "2.9.0");
assert.equal(idOf("2.8.0-3d04bac2"), "3d04bac");
assert.equal(idOf("2.9.0-bb9e13d-dirty"), "bb9e13d");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "agda-lsp-versions-"));
process.env.HOME = path.join(dir, "home");
const script = (file, body) => {
  fs.writeFileSync(file, `#!/bin/sh\n${body}\n`);
  fs.chmodSync(file, 0o755);
};
script(path.join(dir, "agda-dev"), 'case "$1" in --version) echo "Agda version 2.9.0-a0fa0bc";; --print-agda-data-dir) echo /data/dev;; esac');
script(path.join(dir, "agda-lsp-a0fa0bc"), "true");
script(path.join(dir, "agda-lsp"), "true");
const base = { serverPath: path.join(dir, "agda-lsp"), agdaVersion: "", agda: "", env: {} };

const matched = await resolve({ ...base, agda: path.join(dir, "agda-dev") });
assert.equal(matched.kind, "server");
assert.equal(matched.server.command, path.join(dir, "agda-lsp-a0fa0bc"));
assert.equal(matched.server.env.Agda_datadir, "/data/dev");
assert.equal(matched.server.label, "2.9.0-a0fa0bc");

const overridden = await resolve({ ...base, agda: path.join(dir, "agda-dev"), agdaVersion: "bb9e13d" });
assert.deepEqual(overridden, { kind: "missing", id: "bb9e13d", label: "2.9.0-bb9e13d" });
script(path.join(dir, "agda-lsp-bb9e13d"), "true");
const corrected = await resolve({ ...base, agda: path.join(dir, "agda-dev"), agdaVersion: "bb9e13d" });
assert.equal(corrected.server.command, path.join(dir, "agda-lsp-bb9e13d"));
assert.equal(corrected.server.env.Agda_datadir, "/data/dev");

const chosen = await resolve({ ...base, agdaVersion: "a0fa0bc" });
assert.equal(chosen.kind, "server");
assert.equal(chosen.server.command, path.join(dir, "agda-lsp-a0fa0bc"));

const missing = await resolve({ ...base, agdaVersion: "1234567" });
assert.deepEqual(missing, { kind: "missing", id: "1234567", label: "1234567" });

const project = path.join(dir, "project");
const nested = path.join(project, "src", "Deep");
fs.mkdirSync(nested, { recursive: true });
assert.equal(findVersionFile(nested), undefined);
fs.writeFileSync(path.join(project, ".agda-version"), "\n  2.9.0-a0fa0bc4  \n");
assert.deepEqual(findVersionFile(nested), { file: path.join(project, ".agda-version"), id: "a0fa0bc" });
fs.writeFileSync(path.join(project, "src", ".agda-version"), "");
assert.throws(() => findVersionFile(nested), /is empty/);
fs.rmSync(path.join(project, "src", ".agda-version"));

const versionFile = path.join(project, ".agda-version");
const pinned = await resolve({ ...base, agda: path.join(dir, "agda-dev"), agdaVersion: "a0fa0bc", versionFile });
assert.equal(pinned.server.command, path.join(dir, "agda-lsp-a0fa0bc"));
assert.equal(pinned.server.env.Agda_datadir, "/data/dev", "the configured agda's data directory is used when it is the pinned version");
assert.equal(pinned.server.label, "2.9.0-a0fa0bc");
assert.equal(pinned.server.versionFile, versionFile);
const otherAgda = await resolve({ ...base, agda: path.join(dir, "agda-dev"), agdaVersion: "bb9e13d", versionFile });
assert.equal(otherAgda.server.command, path.join(dir, "agda-lsp-bb9e13d"));
assert.equal(otherAgda.server.env.Agda_datadir, undefined, "another version's data directory is not used");
assert.equal(otherAgda.server.label, "bb9e13d");
const unbuilt = await resolve({ ...base, agdaVersion: "7654321", versionFile });
assert.deepEqual(unbuilt, { kind: "missing", id: "7654321", label: "7654321" });

fs.rmSync(dir, { recursive: true });
assert.equal(matchedAgda({ agdaVersion: "bb9e13d", versionScope: 1, agda: "/a/agda-2.9", agdaScope: 1 }), "/a/agda-2.9", "agdaVersion beside agda corrects its commit");
assert.equal(matchedAgda({ agdaVersion: "2.9.0", versionScope: 2, agda: "/a/agda-2.9", agdaScope: 1 }), "", "a workspace's agdaVersion does not take the user's agda");
assert.equal(matchedAgda({ agdaVersion: "", versionScope: 0, agda: "/a/agda-2.9", agdaScope: 1 }), "/a/agda-2.9", "agda alone is used");
{
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "agda-lsp-servers-"));
  for (const v of ["2.8.0", "2.9.0", "bb9e13d"]) fs.writeFileSync(path.join(dir, `agda-lsp-${v}`), v);
  fs.symlinkSync("agda-lsp-2.9.0", path.join(dir, "agda-lsp-da046d6"));
  fs.symlinkSync("agda-lsp-2.8.0", path.join(dir, "agda-lsp-3d04bac"));
  const listed = distinctServers(["2.8.0", "2.9.0", "3d04bac", "bb9e13d", "da046d6"].map((id) => ({ id, path: path.join(dir, `agda-lsp-${id}`) })));
  assert.deepEqual(listed.map((s) => [s.id, s.aliases]), [["2.9.0", ["da046d6"]], ["2.8.0", ["3d04bac"]], ["bb9e13d", []]], "each server once, under its release, newest first");
  fs.rmSync(dir, { recursive: true });
}
assert.equal(expandHome("~/.local/bin/agda-lsp"), path.join(os.homedir(), ".local/bin/agda-lsp"));
assert.equal(expandHome("agda-lsp"), "agda-lsp");
assert.equal(expandHome("/opt/~/agda-lsp"), "/opt/~/agda-lsp");

console.log("versions: passed");
