import { runTests } from "@vscode/test-electron";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const extension = path.resolve(here, "../..");
const repository = path.resolve(extension, "../..");
const server = execFileSync("cabal", ["list-bin", "exe:agda-lsp"], { cwd: repository, encoding: "utf8" }).trim();
const scratch = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), "agda-lsp-e2e-"));
const workspace = path.join(scratch, "workspace");
fs.cpSync(path.join(repository, "test", "fixtures"), workspace, { recursive: true });
fs.rmSync(path.join(workspace, "_build"), { recursive: true, force: true });
fs.mkdirSync(path.join(workspace, ".vscode"));
fs.writeFileSync(path.join(workspace, ".vscode", "settings.json"), JSON.stringify({ "agda-lsp.server.path": server, "agda-lsp.keybindings": false }));
fs.mkdirSync(path.join(scratch, "agda"));
const installed = "/Applications/Visual Studio Code.app/Contents/MacOS/Code";

await runTests({
  ...(fs.existsSync(installed) ? { vscodeExecutablePath: installed } : {}),
  extensionDevelopmentPath: extension,
  extensionTestsPath: path.join(here, "suite.cjs"),
  launchArgs: [workspace, "--disable-extensions", "--disable-workspace-trust", "--user-data-dir", path.join(scratch, "user"), "--extensions-dir", path.join(scratch, "extensions")],
  extensionTestsEnv: { AGDA_DIR: path.join(scratch, "agda"), AGDA_LSP_WORKSPACE: workspace },
});
