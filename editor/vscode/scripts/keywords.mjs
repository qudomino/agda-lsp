import fs from "node:fs";

const file = new URL("../syntaxes/agda.tmLanguage.json", import.meta.url);
const words = fs.readFileSync(0, "utf8").split("\n").filter((w) => w).sort();
const grammar = JSON.parse(fs.readFileSync(file, "utf8"));
const rule = grammar.patterns.find((p) => p.name === "keyword.other.agda");
const boundary = `[^\\s(){};.@"]`;
rule.match = `(?<!${boundary})(${words.join("|")})(?!${boundary})`;
fs.writeFileSync(file, JSON.stringify(grammar, null, 2) + "\n");
