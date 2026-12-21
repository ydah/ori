# Ori

Ori is a statically typed language for writing parsers.
You can build syntax trees from a grammar, process them with pattern matching, and write tests in the same file.

## Build and run Ori

You need Ruby 3.3 or later, Bundler, Git, a C11 compiler, and Make.
Run these commands from the repository root.

```console
$ bundle install
$ bundle exec rake compile test
$ exe/ori run test/fixtures/ok/hello.ori
Hello, Ori!
$ exe/ori run test/fixtures/ok/calc_ast.ori
Add(Num(1), Mul(Num(2), Num(3))) = 7
$ exe/ori run test/fixtures/ok/json.ori
Object([("a", Array([Number(1.0), Number(2.0), Null]))])
```

`ori run` checks names and types before calling `main`.
`ori check FILE` reports grammar and type errors without running the program.
`ori parse FILE` prints the syntax tree as an S-expression.

## Write a grammar

Save this example as `sum.ori`.
The `sum` rule is left-recursive because its first alternative starts with a call to `sum` itself.
The expression to the right of `=>` adds the values captured as `l` and `r`.

```ori
grammar Calc {
  skip = " "
  pub rule sum: Int = l:sum "+" r:number => l + r | number
  token number: Int = re"[0-9]+" => @text.to_int()
}

test "adds numbers while skipping spaces" {
  assert_eq(Calc.sum.parse("1 + 2 + 3")?, 6)
}
```

```console
$ exe/ori test sum.ori
ok adds numbers while skipping spaces
0 of 1 test failed
$ exe/ori repl sum.ori
ori> :parse Calc.sum "20 + 22"
Ok(42)
ori> :quit
```

Enter expressions and declarations in the REPL one line at a time.
Use `:trace` to rerun the last `:parse` command and see which rules the parser tried at each byte offset.

`parse` returns `Ok` when the grammar matches the entire input, including any leading and trailing text matched by `skip`.
If parsing fails, call `render()` on the error inside `Err` to see where it failed.
Use `parse_partial` to get both the value after error recovery and the diagnostics.

## Test the calculator

The [calculator grammar](test/fixtures/ok/calc_grammar.ori) uses `import calc/ast.{...}` to import the [syntax tree types](test/fixtures/ok/calc/ast.ori).
Ori resolves import paths relative to the file containing the `import`.
Mark declarations with `pub` to make them available to other modules.

```console
$ exe/ori test test/fixtures/ok/calc_grammar.ori
ok builds a tree that respects operator precedence
ok reports the location of a missing closing parenthesis
0 of 2 tests failed
```

`assert_snapshot` compares a value with the expected output in the `__snapshots__/` directory next to the test file.
The two numbers in each filename identify the test in declaration order and the snapshot call within that test.
Run this command only to create snapshots or accept changes to the expected output.

```sh
exe/ori test --update-snapshots test/fixtures/ok/calc_grammar.ori
```

## Format source files

`ori fmt FILE` uses two spaces per indentation level and adjusts spacing around operators and delimiters.
It parses the formatted source again and writes the file only if the syntax tree matches the original.
It leaves symbolic links and files with syntax errors untouched.

| Command | Behavior |
| --- | --- |
| `exe/ori fmt sum.ori` | Format the file in place. |
| `exe/ori fmt --check sum.ori` | Leave the file unchanged. Exit with 0 if already formatted or 1 if formatting is needed or an error occurs. |
| `exe/ori fmt - < sum.ori` | Read from standard input and write the formatted source to standard output. |

## Use Ori in an editor

Configure your editor's LSP client to run `ori lsp` for `.ori` files.
To run from a local checkout, use the absolute path to `exe/ori` as the command and pass `lsp` as its argument.
The language server communicates over standard input and output.

When you open or edit a file, the server receives the full document and runs the same checks as `ori check`.
If an imported file is open in the editor, the server includes unsaved changes in its checks.
Code completion and Go to Definition also use unsaved changes.
For example, after `import lib as m`, type `m.` to see the names that `lib.ori` exports.
Invoke Go to Definition on `hello` in `m.hello()` to open its declaration in `lib.ori`.

Both features support local variables, parameters, types, and grammar rules.
For member completion, the type checker infers the type of the expression to the left of `.`.
If `users` has type `List[User]`, both `users[0].` and `users.get(0).unwrap().` suggest fields and methods of `User`.
The suggestions for `users.map(fn(u) => u.name).` depend on the type of `name`.
The server offers no suggestions when it cannot infer the type. Built-in functions and methods have no source locations to jump to.

Formatting a document in the editor returns a set of edits that produces the same result as `ori fmt`.

`ori lsp FILE RULE` serves the language that a grammar defines instead, driven by annotations on its rules:
`@fold`, `@highlight("type")`, `@symbol("kind")`, `@scope`, `@def(label)`, `@ref(label)`, and `@doc`.
[Mini](test/fixtures/lang/mini.ori) is a small example, and `ori lsp grammar/ori.ori program` serves Ori itself from [its grammar](grammar/ori.ori).

## Check, trace, and export grammars

| Command | Result |
| --- | --- |
| `exe/ori grammar check test/fixtures/lr/calc.ori` | Checks a grammar as a PEG and, with Lrama, as a CFG, and prints counterexamples for conflicts |
| `exe/ori trace test/fixtures/ok/json.ori document input.json` | Lists every rule the parse tried, in order, and what it matched |
| `exe/ori playground` | Serves a page on `http://127.0.0.1:8000` that shows the syntax tree, diagnostics, and trace as you type |
| `exe/ori grammar export orib test/fixtures/ok/json.ori out` | Writes the grammar for the C runtime; `tree-sitter`, `textmate`, and `diagram` are the other formats |

## Choose a parsing backend

Grammars parse as PEGs by default.
`@backend(lr)` before `grammar` builds IELR(1) tables with Lrama and reports conflicts as errors unless a rule declares them with `@expect`.
`@backend(gll)` keeps every parse of an ambiguous grammar; `@reject` and `@not_followed_by` narrow them, and input that stays ambiguous gets an `AMBIGUOUS` node and diagnostic E0920 that lists each reading.
On a single rule, `@backend(gll)` makes only that rule generalized.
See [the GLL examples](test/fixtures/v1/gll.ori).

`parse_tree` returns a concrete syntax tree that keeps whitespace and comments, recovers from errors, and reparses incrementally after `edit`.
Quotes such as `` Expr.expr`1 + ${x}` `` build and match trees, `rewrite` declarations transform them, `attr` declarations compute attributes on nodes, and `print()` turns them back into text.
The [examples in test/fixtures/v1](test/fixtures/v1) show each of these features.

## Use parsers outside Ruby

The C runtime in [ext/ori/runtime.c](ext/ori/runtime.c) loads `.orib` files through the API in [ext/ori/ori.h](ext/ori/ori.h) and builds the same trees as `parse_tree`, within limits on steps, depth, memory, and stack.
It runs no actions.
`bundle exec rake wasm` builds it for WebAssembly with Emscripten; [wasm/ori.mjs](wasm/ori.mjs) is the JavaScript binding.

```console
$ bundle exec rake wasm
$ node wasm/parse.mjs out/json_grammar.orib document < input.json
{"tree":{"kind":"value","start":0,"end":16,"children":[...]},"diagnostics":[]}
```

The [language specification](docs/spec.md) describes Ori and its compatibility rules, and [docs/targets.md](docs/targets.md) reports progress toward the 1.0 targets.

## Develop Ori

Ori's C extension uses the parser that Lrama generates from [parser.y](ext/ori/parser.y).
The language server and formatter share this parser, so we test them alongside grammar changes and ship them in the same gem.
Ori loads each Ruby module when you invoke the corresponding command.

After type checking, the [compiler written in Ruby](lib/ori/interp/compiler.rb) translates functions and expressions into bytecode for the [C virtual machine](ext/ori/vm.c).
Ori compiles the rules in a `grammar` block into [grammar bytecode](lib/ori/peg/ir.rb) for the [PEG virtual machine](ext/ori/peg_vm.c).
Ruby handles built-in functions, pattern matching, memoization of grammar rules, and diagnostics.

Ori uses unreleased features of [ruby/lrama](https://github.com/ruby/lrama), so the `Gemfile` pins a commit of its master branch; CI also runs the tests on the latest master.
To try another commit, set `LRAMA_REF` to it, run `bundle update lrama --conservative`, and regenerate the parser with `bundle exec rake -B parser`.

[grammar/ori.ori](grammar/ori.ori) writes Ori's syntax as an Ori grammar, and `test/test_self_host.rb` checks that it builds the same trees as `parser.y`.
Change both when you change the syntax.

| Command | What to check |
| --- | --- |
| `bundle exec rake parser compile test` | Grammar conflicts, the C extension build, and the full test suite |
| `bundle exec make grammar` | Compare parse tables before and after grammar expansion and compare LALR with IELR. |
| `bundle exec make check` | Run the same comparisons, check whether inputs are accepted, rejected, or incomplete, and verify lexer output and parser traces. |
| `bundle exec make asan && N=500 SEED=1 ruby tools/fuzz.rb` | AddressSanitizer and UBSan checks on inputs generated by Lrama and on existing examples |
| `bundle exec rake diagram` | The syntax diagram in `tmp/grammar.html` |
| `bundle exec rake build` | The gem in `pkg/`. It includes the generated C sources, so installation does not require Lrama. |

Run `UPDATE=1 bundle exec rake test` to update the expected syntax trees.
This updates the S-expressions in `test/snapshots/` independently of the snapshots that Ori tests use with `assert_snapshot`.

The static checker rejects indirect left recursion in grammars.
If deep recursion hits Ruby's stack limit, increase the stack size with the `RUBY_THREAD_VM_STACK_SIZE` environment variable.

### Check grammar changes with Lrama

Ori uses parameterized rules and Lrama's standard `preceded`, `terminated`, and `delimited` rules for arguments and type annotations.
Typed `%inline` rules handle assignment operators and distinguish `rule` from `token`. The `lr.eliminate-unit-rules` option removes redundant reductions.
With `api.token.raw` enabled, the lexer returns the token constants from the generated `parser.h`.

`make grammar` saves the grammar expanded by `--only-preprocess` to `build/expanded.y` and the state transitions of the original grammar to `build/parser.json`.
The check fails if `lrama diff` detects differences after expansion or between the LALR and IELR tables.
See `build/grammar.output` for lookaheads by state, conflicts resolved by precedence, and unused rules.

`make check` passes two sets of tokens to `lrama interpret`. One comes from [handwritten token sequences](test/fixtures/sentences.txt) and the other from running Ori's lexer on the sample files.
Start each line with `+` for accepted input, `-` for rejected input, or `~` for incomplete input.
The results and the concrete syntax trees for accepted inputs go to `build/sentences.jsonl`.
Use these commands to inspect individual files.

```sh
build/ori_parse --sentence test/fixtures/ok/hello.ori | bundle exec lrama interpret --show-cst ext/ori/parser.y
build/ori_parse --trace -q test/fixtures/newlines.ori
```

With `--trace`, `%printer` displays node kinds and operators.

The fuzzer uses `lrama random-sentence --concrete` and [sample token spellings](tools/ori_tokens.json) to generate inputs.
Set `N=0` to check only the generated inputs. Increase `N` to also test inputs created by inserting, deleting, or duplicating characters in generated inputs and existing examples.

### Compare execution times before and after introducing the virtual machines

Use the same versions of Ruby and Lrama in both checkouts and run `bundle exec rake parser compile` in each.
Pass the two directories to the [benchmark script](tools/bench.rb), starting with the earlier checkout.

```sh
ruby tools/bench.rb ../ori-before .
```

The `sum` workload adds the integers from 1 through 50,000 in a loop.
The `json` workload uses the [sample grammar](test/fixtures/ok/json.ori) to parse 100 objects containing arrays, then converts the result to a string and prints it.
`warm` times the second call to `main` after loading the declarations and running the program once.
`cli` measures a fresh `ori run` process from startup to exit, including type checking and compilation.
The script measures each case seven times, alternating the order of the two checkouts and verifying the output on every run.

The table shows median times in milliseconds, with the minimum and maximum in parentheses, on an Apple M4 Pro with Ruby 3.4.13 and Lrama `e537f7b`.

| Workload | Mode | Before `bd0c55d` | After `6a1ece3` |
| --- | --- | ---: | ---: |
| sum | warm | 45.11 (43.65–46.88) | 46.47 (44.76–55.39) |
| sum | cli | 93.22 (91.82–103.29) | 96.60 (93.70–97.17) |
| json | warm | 25.45 (25.05–25.82) | 16.15 (15.88–16.28) |
| json | cli | 78.86 (76.23–94.49) | 71.86 (68.11–82.70) |

Median time for parsing and printing JSON fell by about 37% in `warm` mode.
For JSON with startup included and for both `sum` runs, the timing ranges overlapped and showed no consistent speedup.

### Speed up integer arithmetic

The C virtual machine handles arithmetic and comparisons on small integers. A `for` loop that binds a single variable skips pattern matching on each iteration.
Ruby handles large integers, multiplication overflow, and division by zero to preserve Ori's 64-bit integer range and the source locations of errors.

We repeated the benchmarks in the same environment before and after these changes.
The `mixed` workload runs 20,000 iterations of multiplication, addition, remainder, comparison, and conditional subtraction.
The table shows the median and range of seven runs in milliseconds.

| Workload | Mode | Before `a141095` | After `59bfc49` |
| --- | --- | ---: | ---: |
| sum | warm | 45.48 (44.53–47.46) | 35.06 (34.13–36.37) |
| sum | cli | 96.16 (93.32–100.14) | 86.15 (82.76–96.00) |
| mixed | warm | 40.80 (40.53–41.12) | 21.86 (21.03–22.28) |
| mixed | cli | 92.14 (90.21–106.01) | 72.38 (72.11–80.88) |
| json | warm | 16.36 (15.89–16.86) | 16.20 (15.97–18.13) |
| json | cli | 69.79 (67.53–73.71) | 69.96 (68.12–76.50) |

In `warm` mode, median execution time fell by about 23% for `sum` and 46% for `mixed`.
With startup included, median time fell by about 21% for `mixed`. The timing ranges for `sum` overlapped.
Neither mode showed a clear difference for JSON.
