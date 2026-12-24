import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const ctrl = (letter) => String.fromCharCode(letter.charCodeAt(0) & 31);
const command = (letter) => [ctrl("C"), letter === "SPC" ? "\0" : ctrl(letter)];
const reading = 1300;

const common = {
  project: "project",
  setup: "setup.lua",
  columns: 90,
  rows: 17,
  env: ({ work }) => {
    const agda = join(work, "agda");
    mkdirSync(agda);
    return { AGDA_DIR: agda, AGDA_LSP_PLUGIN: fileURLToPath(new URL("../../editor/nvim", import.meta.url)) };
  },
};

export const scenes = {
  "case-split": {
    ...common,
    file: "Double.agda",
    async prepare({ type, shows }) {
      await shows("No goals");
      await type("G");
    },
    async play({ type, shows, sleep }) {
      await type("odouble n = ?");
      await shows("Goal ?0");
      await sleep(reading);
      await type(command("C"));
      await sleep(700);
      await type("n\r");
      await shows("double (suc n)");
      await shows("Goal ?0");
      await sleep(reading);
      await type("zero");
      await type(command("SPC"));
      await shows("double zero = zero");
      await sleep(reading);
      await type(command("F"));
      await sleep(reading);
      await type("suc (suc (double n))", 80);
      await type(command("SPC"));
      await shows("double (suc n) = suc (suc (double n))");
      await shows("No goals");
    },
  },
  proof: {
    ...common,
    file: "Assoc.agda",
    async prepare({ type, shows }) {
      await shows("?1 :");
      await type("10G");
    },
    async play({ type, shows, sleep }) {
      await type(command("F"));
      await shows("Goal ?0");
      await sleep(reading);
      await type(command("R"));
      await shows("assoc zero b c = refl");
      await sleep(reading);
      await type(command("F"));
      await shows("a : Nat");
      await sleep(reading);
      await type("icong suc", 80);
      await type(command("R"));
      await shows("cong suc {! !}");
      await sleep(reading);
      await type(command("A"));
      await shows("cong suc (assoc a b c)");
      await shows("No goals");
    },
  },
  hover: {
    ...common,
    file: "Hover.agda",
    async prepare({ type, shows }) {
      await shows("No goals");
      await type("12G");
    },
    async play({ type, shows, sleep }) {
      await type("f=w", 200);
      await sleep(400);
      await type("K");
      await shows("function");
      await sleep(reading);
      await type("K");
      await sleep(700);
      await type("f≡", 400);
      await sleep(700);
      await type("\r");
      await shows("module Agda.Builtin.Equality");
    },
  },
};
