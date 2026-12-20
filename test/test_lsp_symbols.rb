# frozen_string_literal: true

require_relative "test_helper"
require "ori/lsp/symbols"
require "tmpdir"

class TestLSPSymbols < Minitest::Test
  def visible(text, receiver = nil, sources: {}, dir: "/tmp")
    prefix, suffix = text.split("^", 2)
    source = Ori::Source.new(prefix + suffix, path: File.join(dir, "main.ori"))
    assert_empty Ori::Parser.parse(source.text).diagnostics
    Ori::LSP::Symbols.new(source, sources).visible(prefix.bytesize, receiver)
  end

  def test_block_order_shadowing_and_name_ranges
    code = 'fn f(x: Int) { print("あ"); let x = ^x; let later = 1; x }'
    assert_equal 5...6, visible(code).fetch("x").loc
    entries = visible(code.sub("^x;", "x;").sub("; x }", "; ^x }"))
    assert_equal %w[f later x], entries.keys.sort
    assert_equal code.b.index("x ="), entries.fetch("x").loc.begin
    assert_equal %w[f x], visible(code).keys.sort
  end

  def test_type_parameters_are_scoped_to_the_declaration
    entry = visible("fn f[T](p: ^T) -> T { p }").fetch("T")
    assert_equal 5...6, entry.loc
    refute visible("type Box[T] = List[T]; fn f() { ^f() }").key?("T")
  end

  def test_nested_scopes
    code = "fn f(xs) { for x in xs { match x { A(a) => a, B(b) if b => fn(z) { ^z } } } }"
    assert_equal %w[b f x xs z], visible(code).keys.sort
    assert_equal %w[f xs], visible("fn f(xs) { for x in ^xs {} }").keys.sort
  end

  def test_imports
    Dir.mktmpdir do |dir|
      path = File.join(dir, "dep.ori")
      File.write(path, "pub fn old() {}")
      code = "import dep.{run} as d; fn f() { d.^run() }"
      assert_equal %w[old], visible(code, ["d"], dir: dir).keys
      sources = { path => "fn hidden() {}; pub fn run() {}" }
      exports = visible(code, ["d"], dir: dir, sources: sources)
      assert_equal %w[run], exports.keys
      entry = visible(code, dir: dir, sources: sources).fetch("run")
      assert_equal path, entry.source.path
      assert_equal "run", entry.source.slice(entry.loc)
      assert_equal exports["run"], entry
      assert_empty visible("import dep; fn f(dep) { dep.^run() }", ["dep"], dir: dir)
    end
    assert_nil visible("import std/list; fn f() { list.^map() }", ["list"]).fetch("map").loc
  end

  def test_peg_reference_and_action_resolve_different_names
    code = 'fn num() -> Int { 1 }; grammar G { rule num = "a" pub rule start = num => num() }'
    assert_equal code.index("num ="), visible(code.sub("= num =>", "= ^num =>")).fetch("num").loc.begin
    assert_equal code.index("num()"), visible(code.sub("=> num()", "=> ^num()")).fetch("num").loc.begin
  end

  def test_grammar_and_labels
    grammar = 'grammar G { token digit = re"[0-9]" pub rule num = n:digit => ^n }'
    assert_equal %w[G n], visible(grammar).keys.sort
    assert_equal %w[num], visible(grammar.delete("^") + "; fn f() { G.^num }", ["G"]).keys
    code = "import dep; fn f() { dep.G.^num }"
    assert_equal %w[num], visible(code, %w[dep G], sources: { "/tmp/dep.ori" => "pub " + grammar.delete("^") }).keys
  end

  def test_constructor_members_and_top_level_order
    code = "struct P { x: Int }; let p = P(1); let q = ^p; let later = 0"
    assert_equal %w[P p], visible(code).keys.sort
    assert_equal %w[x], visible(code.delete("^") + "; fn f() { p.^x }", ["p"]).keys
    sources = { "/tmp/dep.ori" => "pub struct P { x: Int }; fn P.private_fn(self) {}" }
    code = "import dep; fn f() { let p = dep.P(1); p.^x }"
    assert_equal %w[x], visible(code, ["p"], sources: sources).keys
  end

  def test_infers_members_across_generics_chains_and_scopes
    declarations = "struct P { value: Int }; fn P.copy(self) -> P { self }; fn id[T](x: T) -> T { x }; "
    [
      "let p = id(P(1)); p.^value",
      "[P(1)][0].copy().^value",
      "[P(1)].map(fn(p) => p.^value)",
      "match Some(P(1)) { Some(p) => p.^value, None => 0 }",
      "Some(P(1)).unwrap().^value"
    ].each do |body|
      members = visible(declarations + "fn f() { #{body} }", :expression)
      assert_equal %w[copy value], members.keys.sort
      assert_equal declarations.index("value"), members["value"].loc.begin
    end
  end

  def test_infers_conditional_builtin_members
    assert_includes visible('fn f() { ["a"].^join() }', :expression), "join"
    refute_includes visible('fn f() { [1].^join() }', :expression), "join"
    assert_includes visible('fn f() { "123".to_int_checked().^unwrap() }', :expression), "unwrap_err"
    refute_includes visible('fn f() { Some(1).^unwrap() }', :expression), "unwrap_err"
    assert_empty visible('fn f() { missing().^x }', :expression)
  end

  def test_inferred_grammar_exposes_only_public_entry_points
    grammar = "grammar G { rule hidden = any pub rule wrap[x] = x pub rule start = hidden }; "
    members = visible(grammar + "fn f() { [G][0].^start }", :expression)
    assert_equal ["start"], members.keys
    assert_equal grammar.index("start"), members["start"].loc.begin
    assert_equal members.keys, visible(grammar + "fn f() { G.^start }", ["G"]).keys
  end

  def test_imported_complex_member_locations
    source = "pub struct P { x: Int }; pub fn P.get(self) -> Int { self.x }; pub fn make() -> P { P(1) }"
    code = "import dep as d; struct P { wrong: Int }; fn f() { d.make().^get() }"
    members = visible(code, :expression, sources: { "/tmp/dep.ori" => source })
    assert_equal %w[get x], members.keys.sort
    members.each do |name, entry|
      assert_equal "/tmp/dep.ori", entry.source.path
      assert_equal name, entry.source.slice(entry.loc)
    end
  end

  def test_uses_recovered_declarations_for_incomplete_buffers
    source = Ori::Source.new("broken statement; fn f() { print([1].x")
    members = Ori::LSP::Symbols.new(source, {}).visible(source.text.bytesize - 1, :expression)
    assert_includes members, "get"
  end

  def test_struct_and_enum
    code = "struct P { x: Int }; fn P.get(self) { self.x }; fn f(p: P) { p.^get() }"
    assert_equal %w[get x], visible(code, ["p"]).keys.sort
    assert_equal %w[A B], visible("enum E { A, B }; fn f() { E.^A }", ["E"]).keys.sort
  end
end
