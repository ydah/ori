# The Ori language

This document specifies Ori, edition 1.
Where it and the implementation disagree, the disagreement is a bug in one of them.

## 1. Source files

A source file is UTF-8 text with the extension `.ori`.
A program is the declarations of one file and of the files it imports.

## 2. Lexical structure

The lexer is `ext/ori/lexer.c`.

### 2.1 Whitespace and comments

Spaces, tabs, carriage returns, and newlines separate tokens.
`//` starts a comment that runs to the end of the line.
`/*` starts a comment that ends at the matching `*/`; block comments nest.
A comment that starts with `///` documents the declaration after it.

### 2.2 Newlines

A newline ends a statement when all of these hold:

- the newline is at the top level or directly inside `{ }` that are not the braces of a grammar, and not inside `( )`, `[ ]`, or an interpolation;
- the token before it is an identifier, a literal, `_`, `true`, `false`, `return`, `break`, `continue`, `)`, `]`, `}`, `?`, a quote, or `#Name`;
- the token after it is not `.`, `|`, `|>`, `&&`, `||`, or `else`.

Other newlines are whitespace.
A `;` also ends a statement.

### 2.3 Identifiers and keywords

An identifier starts with a letter, `_`, or a non-ASCII character, and continues with those or digits.
An identifier that starts with an uppercase letter names a type, a constructor, or a grammar; other identifiers name values, fields, and rules.
`_` alone is the wildcard.

These words are always keywords:
`as break continue else enum false fn for if import in let match pub return struct true var while`.

These words are keywords only in context, so they remain usable as names elsewhere:

| Word | Keyword when |
|---|---|
| `grammar`, `type`, `trait`, `impl`, `attr`, `rewrite` | the next token starts with an uppercase letter |
| `test`, `prop` | the next token is a string |
| `extends` | it follows `grammar Name` |
| `rule`, `token`, `skip`, `precedence`, `override` | it is directly inside the braces of a grammar |

`@name` is an attribute or, in a rule action, one of `@text` and `@span`.
`#Name` labels an alternative of a rule.

### 2.4 Literals

| Literal | Form |
|---|---|
| Integer | Decimal digits, or `0x` hexadecimal or `0b` binary digits; `_` may separate digits. Values are 64-bit signed |
| Float | Digits with a fraction `.d`, an exponent `e±d`, or both |
| String | `"…"` on one line, with escapes `\n \t \r \0 \\ \" \' \$ \u{hex}` and interpolations `${expr}` |
| Character | `'c'`, one character or one escape |
| Regular expression | `re"…"`, passed to the regular expression engine unchanged |
| Quasi-quote | `` `…` `` across lines, with escapes ``\` \$ \\`` and holes `${…}` |

## 3. Syntax

The syntax is the grammar `grammar/ori.ori`, written in Ori.
It reads the tokens of section 2 and builds the same trees as the production parser `ext/ori/parser.y`;
`test/test_self_host.rb` checks that the two agree on every source of the test corpus.
Operators bind from loosest to tightest as follows; binary operators associate to the left.

| Level | Operators |
|---|---|
| 1 | `\|>` |
| 2 | `\|\|` |
| 3 | `&&` |
| 4 | `==` `!=` (no chaining) |
| 5 | `<` `<=` `>` `>=` (no chaining) |
| 6 | `..` `..=` (no chaining) |
| 7 | `+` `-` |
| 8 | `*` `/` `%` |
| 9 | prefix `-` `!` |
| 10 | call `f(x)`, index `x[i]`, member `x.f`, `?`, quote rule `x` `` `…` `` |

A lambda `fn(x) => body` may be the last operand of any operator, and its body extends as far right as possible.

## 4. Declarations

| Declaration | Meaning |
|---|---|
| `import a/b` | Load `a/b.ori` relative to the importing file; `import a/b.{X, y}` selects names and `as m` renames the module |
| `fn f[T: Bound](x: T) -> R { … }` | A function; `fn Type.m(self, …)` defines a method |
| `struct S[T] { f: T }` | A record type |
| `enum E[T] { A, B(T), C(name: T) }` | A sum type |
| `type T[A] = …` | A type alias |
| `trait T[A] { fn m(self) -> R }` and `impl T for Type { … }` | Interfaces; a trait method with a body is a default |
| `attr Type.name: R = expr` | An attribute computed on demand on syntax tree nodes |
| `rewrite Name for Type { pattern => expr }` | A rewrite system, applied with a strategy |
| `let p = expr` | A top-level constant |
| `grammar G { … }` | A grammar (section 8) |
| `test "name" { … }`, `prop "name" for p in gen { … }` | A test and a property test, run by `ori test` |

`pub` exports a declaration from its module.
Attributes such as `@backend(lr)` may precede a declaration.

## 5. Types

Types are checked statically with inference; a function's parameter and result types may be omitted where inference determines them.

Built-in types are `Int`, `Float`, `Bool`, `Char`, `String`, `List[T]`, `Map[K, V]`, `Option[T]` (`Some`, `None`), `Result[T, E]` (`Ok`, `Err`), tuples `(A, B)`, the unit type `()`, and function types `fn(A) -> R`.
Grammars add `Parser[T]`, `SyntaxTree[T]`, `Syntax`, `ParseError`, `Diagnostic`, `Source`, and `Span`.
`Never` is the type of `panic`, and fits any type.

`expr?` returns early from the enclosing function with the `Err` or `None` of `expr`, and otherwise yields the value inside it.

## 6. Statements and expressions

A block `{ … }` is a sequence of statements; its value is the value of its last statement.
Statements are `let`, `var` (a mutable binding), assignment with `=`, `+=`, or `-=`, `while`, `for p in xs`, `return`, `break`, `continue`, and expressions.
`if` and `match` are expressions; a `match` must cover every value of its subject.

## 7. Patterns

Patterns are `_`, a name, literals (including negative integers), character ranges `'a'..'z'`, constructors with positional or named fields and `..` for the rest, tuples, lists with `..rest`, alternatives `p | q`, bindings `p as x`, and quote patterns that match syntax trees.

## 8. Grammars

A grammar declares rules:

```ori
grammar Calc {
  skip = " "
  pub rule sum: Int = l:sum "+" r:number => l + r | number
  token number: Int = re"[0-9]+" => @text.to_int()
}
```

- `rule` matches structure; `token` matches one token, with no `skip` inside it.
- `skip` matches what may appear between the tokens of rules.
- `pub` rules are entry points: `Calc.sum.parse(text)` returns `Result[Int, ParseError]`.
- A rule may take rule parameters, `rule list[x] = x ("," x)*`.
- `grammar B extends A` inherits the rules of `A`; `override rule` replaces one.

### 8.1 Expressions

| Form | Meaning |
|---|---|
| `"lit"`, `'c'`, `'a'..'z'`, `re"…"` | Text |
| `name`, `name[arg]` | A rule call; `any` matches any character and `eof` the end of input |
| `a b` | Sequence |
| `a \| b` | Ordered choice (PEG); every alternative is tried under `@backend(gll)` |
| `a*`, `a+`, `a?` | Repetition and option |
| `&a`, `!a` | Lookahead without consuming input |
| `l:a` | A label that names the value of `a` in the action |
| `=> expr` | An action that builds the value of the alternative; `@text` and `@span` are the matched text and span |
| `#Name` | A label for the alternative, used in syntax trees and printing |
| `^` | A cut: the choice does not try later alternatives once input after the cut fails |
| `a else error("msg")`, `a else recover(sync, "msg", value)` | Error recovery |
| `precedence atom { left "+" => … }` | Operator precedence levels, loosest first, of kinds `left`, `right`, `nonassoc`, `prefix`, and `postfix` |
| `indent(a)`, `align(a)` | Layout: indentation-delimited blocks and aligned lines |

Direct left recursion is allowed; indirect left recursion is an error under the PEG backend.

### 8.2 Backends

`@backend(peg)` (the default) parses by parsing expression grammar with memoization.
`@backend(lr)` reads the grammar as a context-free grammar and builds IELR(1) tables with Lrama; conflicts are errors unless the rule declares them with `@expect(shift_reduce: n)`.
`@backend(gll)` parses generalized, keeping every parse; `@reject(...)` and `@not_followed_by(...)` narrow the result, and input that remains ambiguous is reported as E0920.
On a rule, `@backend(gll)` makes only that rule generalized.
`@lexer(ori)` makes an LR grammar read the tokens of Ori's own lexer.

### 8.3 Rule attributes

| Attribute | Effect |
|---|---|
| `@memo` | Memoize the rule |
| `@word` | Mark the identifier rule that keywords must not be a prefix of |
| `@expect(shift_reduce: n, reduce_reduce: n)` | Declare LR conflicts |
| `@manual_recovery` | Turn off automatic error recovery inside the rule |
| `@tight` | Print the rule's tokens without spaces between them |
| `@fold`, `@highlight("type")`, `@symbol("kind")`, `@scope`, `@def(l)`, `@ref(l)`, `@doc` | Editor features of `ori lsp FILE RULE` |

## 9. Diagnostics

Every diagnostic has a code: `E` for errors, `W` for warnings, and `N` for notes.

| Codes | Area |
|---|---|
| 0001–0099 | Lexing |
| 0100–0199 | Syntax |
| 0200–0299 | Names |
| 0300–0399 | Types and quotes |
| 0400–0499 | Grammars |
| 0900–0999 | Running parsers and programs, including resource limits |

## 10. Editions and compatibility

Before 1.0, versions are 0.x and may change the language incompatibly; the changelog says how to migrate.

From 1.0 on:

- An incompatible change to the language happens only in a new edition.
  A project selects its edition, and one implementation runs code of every edition.
  Ori has one edition, edition 1, so there is nothing to select yet.
- A diagnostic code keeps its meaning, and a retired code is never reused.
- The C runtime ABI (`ORI_ABI_MAJOR` and `ORI_ABI_MINOR` in `ext/ori/ori.h`) and the `.orib` format carry version numbers.
  A change of the major number breaks compatibility; a change of the minor number does not.
