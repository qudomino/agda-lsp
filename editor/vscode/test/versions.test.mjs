import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { createRequire } from "node:module";

const { idOf, resolve } = createRequire(import.meta.url)("../out/versions.js");

assert.equal(idOf("2.9.0-a0fa0bc"), "a0fa0bc");
assert.equal(idOf("2.9.0"), "2.9.0");
assert.equal(idOf("2.8.0-3d04bac2"), "3d04bac");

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

fs.rmSync(dir, { recursive: true });
console.log("versions: passed");
