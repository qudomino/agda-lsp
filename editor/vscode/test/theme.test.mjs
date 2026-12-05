import assert from "node:assert/strict";
import { createRequire } from "node:module";

const { themeFromPlist, customisationsFor } = createRequire(import.meta.url)("../out/themeFiles.js");

const tmTheme = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>name</key><string>Old &amp; Gold</string>
  <key>settings</key>
  <array>
    <dict><key>settings</key><dict><key>background</key><string>#000000</string></dict></dict>
    <dict>
      <key>name</key><string>Keywords</string>
      <key>scope</key><string>keyword, storage</string>
      <key>settings</key><dict><key>foreground</key><string>#FF0000</string><key>fontStyle</key><string>bold</string></dict>
    </dict>
    <dict>
      <key>scope</key><string>entity.name.function</string>
      <key>settings</key><dict><key>foreground</key><string>#00FF00</string></dict>
      <key>empty</key><dict/>
    </dict>
  </array>
</dict>
</plist>`;
assert.deepEqual(themeFromPlist(tmTheme), {
  tokenColors: [
    { scope: "keyword, storage", settings: { foreground: "#FF0000", fontStyle: "bold" } },
    { scope: "entity.name.function", settings: { foreground: "#00FF00", fontStyle: undefined } },
  ],
});

const setting = {
  rules: { function: "#111111" },
  "[Dot Dark]": { rules: { function: "#222222" } },
  "[Dot Light][Other]": { rules: { function: "#333333" } },
  "[*Dark*]": { rules: { type: "#444444" } },
};
const rules = (theme) => Object.assign({}, ...customisationsFor(setting, theme).map((c) => c.rules ?? {}));
assert.deepEqual(rules("Dot Dark"), { function: "#222222", type: "#444444" }, "a theme's sections apply over the general rules");
assert.deepEqual(rules("Other"), { function: "#333333" }, "a section can name several themes");
assert.deepEqual(rules("Plain"), { function: "#111111" }, "other themes get only the general rules");
console.log("theme: passed");
