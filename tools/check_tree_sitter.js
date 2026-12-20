// Loads a grammar.js written by `ori grammar export tree-sitter` with a stub of the tree-sitter DSL
// and checks that every $.name it refers to is a rule or an external. Usage: node check_tree_sitter.js FILE
const path = require("path");
const used = new Set();
const $ = new Proxy({}, { get: (_, name) => { used.add(name); return { sym: name }; } });
const node = (kind) => (...args) => ({ kind, args });
Object.assign(globalThis, {
  seq: node("seq"), choice: node("choice"), repeat: node("repeat"), repeat1: node("repeat1"),
  optional: node("optional"), token: node("token"), field: node("field"), blank: node("blank"),
  grammar: (g) => g,
});
const g = require(path.resolve(process.argv[2]));
const defined = new Set(Object.keys(g.rules));
for (const rule of Object.values(g.rules)) rule($);
for (const key of ["extras", "externals", "word"]) if (g[key]) g[key]($);
const externals = g.externals ? g.externals($).map((s) => s.sym) : [];
const missing = [...used].filter((name) => !defined.has(name) && !externals.includes(name));
if (missing.length) { console.error(`undefined: ${missing.join(", ")}`); process.exit(1); }
console.log(`${g.name}: ${defined.size} rules`);
