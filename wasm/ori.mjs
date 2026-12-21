// The JavaScript binding of the Ori C runtime, built to WebAssembly with `rake wasm`.
//
//   import { load } from "./ori.mjs";
//   const grammar = await load(orib);          // the bytes of an .orib file
//   const { tree, diagnostics } = grammar.parse("expr", "1 + 2");
//   grammar.free();
import createModule from "./build/ori_runtime.mjs";

let modulePromise;

export async function load(bytes) {
  const m = await (modulePromise ??= createModule());
  const data = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const ptr = m._malloc(data.length);
  m.HEAPU8.set(data, ptr);
  const handle = m._ori_load(ptr, data.length);
  m._free(ptr);
  if (!handle) throw new Error(m.UTF8ToString(m._ori_load_error()));
  return new Grammar(m, handle);
}

class Grammar {
  constructor(m, handle) {
    this.m = m;
    this.handle = handle;
  }

  // Offsets in the result count UTF-8 bytes, as in the Ruby library.
  parse(rule, text) {
    const m = this.m;
    const input = new TextEncoder().encode(text);
    const textPtr = m._malloc(input.length + 1);
    m.HEAPU8.set(input, textPtr);
    const rulePtr = m.stringToNewUTF8(rule);
    const json = m._ori_parse_json(this.handle, rulePtr, textPtr, input.length);
    m._free(rulePtr);
    m._free(textPtr);
    if (!json) throw new Error(`no rule named ${rule}`);
    const result = JSON.parse(m.UTF8ToString(json));
    m._free(json);
    return result;
  }

  free() {
    this.m._ori_grammar_free(this.handle);
    this.handle = 0;
  }
}
