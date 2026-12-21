// node wasm/parse.mjs GRAMMAR.orib RULE < INPUT: prints the tree and diagnostics as JSON.
import { readFileSync } from "node:fs";
import { load } from "./ori.mjs";

const [file, rule] = process.argv.slice(2);
if (!file || !rule) {
  console.error("usage: node wasm/parse.mjs GRAMMAR.orib RULE < INPUT");
  process.exit(2);
}
const grammar = await load(readFileSync(file));
console.log(JSON.stringify(grammar.parse(rule, readFileSync(0, "utf8"))));
grammar.free();
