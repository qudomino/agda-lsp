// Records docs/images/neovim.gif: the first example of the README in Neovim.
//
//   npm install --prefix DIR @xterm/xterm
//   node scripts/demo/record.mjs DIR/node_modules/@xterm/xterm docs/images/neovim.gif
//
// Needs Node 22, Neovim, Google Chrome, Python 3, ffmpeg and an installed agda-lsp. No window opens.
// CHROME names another browser than the default one.
import { execFile, spawn, spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { once } from "node:events";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const here = dirname(fileURLToPath(import.meta.url));
const [xterm, output] = process.argv.slice(2).map((path) => resolve(path));
const chrome = process.env.CHROME ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const [columns, rows, width, height] = [84, 17, 850, 350];
const work = realpathSync(mkdtempSync(join(tmpdir(), "agda-lsp-demo-")));
const editorSocket = join(work, "nvim");

async function until(what, condition) {
  for (let i = 0; i < 600; i++) {
    const value = await condition();
    if (value) return value;
    await sleep(50);
  }
  throw new Error(`waited 30 s for ${what}`);
}

for (const name of ["agda", "config", "state", "data"]) mkdirSync(join(work, name));
const project = join(work, "project");
mkdirSync(project);
copyFileSync(join(here, "Double.agda"), join(project, "Double.agda"));
writeFileSync(join(project, "double.agda-lib"), "name: double\ninclude: .\n");

let editor;
const startEditor = () =>
  spawn("python3", [join(here, "terminal.py"), columns, rows, "nvim", "--clean", "--listen", editorSocket, "-u", join(here, "init.lua"), "Double.agda"], {
    cwd: project,
    env: {
      ...process.env,
      AGDA_DIR: join(work, "agda"),
      AGDA_LSP_PLUGIN: resolve(here, "../../editor/nvim"),
      XDG_CONFIG_HOME: join(work, "config"),
      XDG_DATA_HOME: join(work, "data"),
      XDG_STATE_HOME: join(work, "state"),
    },
    stdio: ["pipe", "pipe", "inherit"],
  });

const windowsText = `join(map(range(1, winnr('$')), {_, w -> join(getbufline(winbufnr(w), 1, '$'), "\\n")}), "\\n")`;
async function shows(text) {
  await until(JSON.stringify(text), async () => {
    const { stdout } = await promisify(execFile)("nvim", ["--server", editorSocket, "--remote-expr", windowsText]).catch(() => ({ stdout: "" }));
    return stdout.includes(text);
  });
}

const page = `<!doctype html><link rel="stylesheet" href="/xterm.css"><script src="/xterm.js"></script>
<style>body { margin: 0; padding: 10px; background: #14161b }</style>
<div id="editor"></div>
<script>
  const terminal = new Terminal({ cols: ${columns}, rows: ${rows}, fontSize: 16, fontFamily: "Menlo, monospace",
    theme: { background: "#14161b" } });
  terminal.open(document.getElementById("editor"));
  terminal.onData((data) => fetch("/input", { method: "POST", body: data }));
  new EventSource("/output").onmessage = (event) =>
    terminal.write(Uint8Array.from(atob(event.data), (c) => c.charCodeAt(0)));
</script>`;

const server = createServer((request, response) => {
  if (request.url === "/output") {
    response.writeHead(200, { "Content-Type": "text/event-stream" });
    editor = startEditor();
    editor.stdout.on("data", (data) => response.write(`data: ${data.toString("base64")}\n\n`));
  } else if (request.url === "/input") {
    request.on("data", (data) => editor.stdin.write(data)).on("end", () => response.end());
  } else if (request.url === "/xterm.js") {
    response.end(readFileSync(join(xterm, "lib/xterm.js")));
  } else if (request.url === "/xterm.css") {
    response.setHeader("Content-Type", "text/css");
    response.end(readFileSync(join(xterm, "css/xterm.css")));
  } else {
    response.setHeader("Content-Type", "text/html; charset=utf-8");
    response.end(page);
  }
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));

const browser = spawn(
  chrome,
  ["--headless", "--disable-gpu", `--user-data-dir=${join(work, "chrome")}`, "--remote-debugging-port=0", `--window-size=${width},${height}`, "about:blank"],
  { stdio: ["ignore", "ignore", "pipe"] },
);
process.on("exit", () => [editor, browser].forEach((child) => child?.kill()));
let messages = "";
browser.stderr.on("data", (data) => (messages += data));
const endpoint = await until("Chrome", () => messages.match(/ws:\/\/\S+/)?.[0]);
const targets = await (await fetch(`http://${new URL(endpoint).host}/json`)).json();
const socket = new WebSocket(targets.find((target) => target.type === "page").webSocketDebuggerUrl);
await new Promise((done) => (socket.onopen = done));
const waiting = new Map();
const frames = [];
let sent = 0;
const send = (method, params = {}) =>
  new Promise((done) => {
    waiting.set(++sent, done);
    socket.send(JSON.stringify({ id: sent, method, params }));
  });
socket.onmessage = ({ data }) => {
  const message = JSON.parse(data);
  if (message.id) return waiting.get(message.id)(message.result);
  if (message.method !== "Page.screencastFrame") return;
  frames.push({ time: message.params.metadata.timestamp, image: message.params.data });
  send("Page.screencastFrameAck", { sessionId: message.params.sessionId });
};
await send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false });
await send("Page.enable");
await send("Page.navigate", { url: `http://127.0.0.1:${server.address().port}/` });
await until("Neovim", () => editor);

async function type(text, pause = 110) {
  for (const key of text) {
    editor.stdin.write(key);
    await sleep(pause);
  }
}
const ctrl = (letter) => String.fromCharCode(letter.charCodeAt(0) & 31);
const give = [ctrl("C"), "\0"];
const reading = 1300;

await shows("No goals");
await type("G");
await send("Page.startScreencast", { format: "png" });
await sleep(700);
await type("odouble n = ?");
await shows("Goal ?0");
await sleep(reading);
await type([ctrl("C"), ctrl("C")]);
await sleep(700);
await type("n\r");
await shows("double (suc n)");
await shows("Goal ?0");
await sleep(reading);
await type("zero");
await type(give);
await shows("double zero = zero");
await sleep(reading);
await type([ctrl("C"), ctrl("F")]);
await sleep(reading);
await type("suc (suc (double n))", 80);
await type(give);
await shows("double (suc n) = suc (suc (double n))");
await shows("No goals");
await sleep(2200);
await send("Page.stopScreencast");

// ffmpeg ignores the duration of the last file in a list, so the last picture is in it twice.
const list = [...frames, { ...frames.at(-1), time: frames.at(-1).time + 2 }].map(({ image, time }, i, all) => {
  const name = join(work, `${String(i).padStart(4, "0")}.png`);
  writeFileSync(name, Buffer.from(image, "base64"));
  return `file '${name}'\nduration ${(all[i + 1]?.time ?? time) - time}`;
});
writeFileSync(join(work, "frames.txt"), `ffconcat version 1.0\n${list.join("\n")}\n`);
const { status } = spawnSync(
  "ffmpeg",
  ["-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", join(work, "frames.txt"), "-vf",
    "fps=12,split[a][b];[a]palettegen=max_colors=64[p];[b][p]paletteuse=dither=none:diff_mode=rectangle", output],
  { stdio: "inherit" },
);
const stopped = [once(editor, "exit"), once(browser, "exit")];
editor.kill();
browser.kill();
await Promise.all(stopped);
rmSync(work, { recursive: true, maxRetries: 5 });
process.exit(status);
