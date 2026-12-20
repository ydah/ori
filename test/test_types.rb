# frozen_string_literal: true

require_relative "test_helper"
require "ori/types/checker"

class TestTypes < Minitest::Test
  def check(src)
    result = Ori::Parser.parse(src)
    assert result.success?, result.diagnostics.map(&:render).join
    Ori::Types::Checker.new(result.source).check(result.ast)
  end

  def codes(src) = check(src).map(&:code)

  def test_builtin_names_can_be_shadowed
    assert_empty codes('fn f() -> String { let abs = fn(x) => "ok"; abs(1) }')
    refute_empty codes('fn f() { let print = fn(x) => (); print() }')
    refute_empty codes('fn f() { let abs = fn(x) => "neg"; print(abs(1) + 1) }')
  end

  def test_only_concrete_public_rules_are_parsers
    refute_empty codes('grammar G { pub rule x[item] = item }; fn f() { print(G.x.parse("a")) }')
    assert_empty codes(%q{grammar G { pub rule x = any else recover(';', "bad", "v") }})
  end

  def test_qualified_type_requires_an_import
    assert_equal ["E0201"], codes("fn f(x: missing.Int) -> Int { x }")
    assert_equal ["E0201"], codes("fn f(x: missing.List[Int]) { print(x) }")
  end

  def test_examples
    %w[hello tour calc_ast json].each do |name|
      assert_empty check(File.read("#{__dir__}/fixtures/ok/#{name}.ori")).map(&:render)
    end
    assert_empty check(File.read("#{__dir__}/fixtures/types/ok/tree.ori")).map(&:render)
  end

  def test_diagnostic_snapshot
    base = "#{__dir__}/fixtures/types/err/bad"
    diagnostics = check(File.read("#{base}.ori")).map do |d|
      "#{d.source.line_col(d.loc.begin).join(':')} #{d.code} #{d.message}\n"
    end
    assert_equal File.read("#{base}.txt"), diagnostics.join
  end

  def test_types_and_scopes
    [
      'fn f(x) { print(x) }',
      'fn f(x: X) { print(x) }',
      'fn f() { let x = 2; x += 1 }',
      'fn f() { var x = 2; x = "x" }',
      'fn f() { if 1 { print(1) } }',
      'fn f() { if true { let x = 1 }; print(x) }',
      'fn f() { let xs = [1, true] }',
      'fn f() { 1 }',
      'fn f() { return 1 }',
      'fn f(x: Int) -> Int { f(true) }',
      'fn f[T](x: T) -> T { 2 }',
      'fn f() { let y = fn(x) => x(x) }',
      'fn f() { let x = [1].map(fn(n) => n + true) }',
      'fn f() { let x = [1].filter(fn(n) => n) }',
      'fn f() { let x = [1].fold(0, fn(a, n) => "x") }',
      'fn f() { let n = Some(1)? }',
      'fn f() -> Option[Int] { let n = Ok(1)?; Some(n) }',
      'fn f() -> Result[Int, String] { let n = Err(1)?; Ok(n) }',
      'fn f() { break }',
      'fn f() { let y = 3.no_such_method() }',
      'fn f() { let x = (fn(x) => x) == (fn(y) => y) }',
      'struct S { n: Int }; fn f() { let x = S(b: 2) }',
      'struct S { n: Int }; fn S.n(self) -> Int { 2 }'
    ].each { |src| refute_empty codes(src), src }
  end

  def test_nested_exhaustiveness
    src = "enum E { A(Bool), B }; fn f(x: E) -> Int { match x { A(true) => 1, B => 0 } }"
    assert_includes check(src).first.message, "A(false)"
    assert_equal %w[W0301], codes("fn f(x: Bool) -> Int { match x { _ => 1, true => 2 } }")
    assert_equal %w[E0304], codes("fn f(x: Bool) -> Int { match x { true if x => 1, false => 2 } }")
    refute_empty codes("fn f(x: Option[Int]) -> Int { match x { Some(n) | None => n } }")
    refute_empty codes("fn f(x: List[Int]) -> Int { match x { [] => 0, [x] => x } }")
    assert_empty codes("fn f(x: List[Int]) -> Int { match x { [] => 0, [x, ..] => x } }")
  end

  def test_peg_actions
    assert_empty codes('grammar G { pub rule text: String = any => @text }')
    refute_empty codes('grammar G { pub rule text: String = any => @span }')
    refute_empty codes('grammar G { pub rule n: Int = x:any => x }')
    refute_empty codes('grammar G { pub rule n: Int = any any }')
    refute_empty codes('grammar G { rule n: String = any }; fn f() { print(G.n) }')
    refute_empty codes('grammar G { pub rule n = any }; fn f() { let x: Int = G.n.parse("n").unwrap() }')
  end

  def test_qualified_variants
    src = "enum E { A(Int) }; fn f() -> Int { match E.A(1) { E.A(n) => n } }"
    assert_empty codes(src)
    refute_empty codes(src.sub("E.A(n)", "F.A(n)"))
    refute_empty codes(src.sub("E.A(1)", "E.A(true)"))
  end

  def test_rule_local_labels_and_recovery
    refute_empty codes('grammar G { pub rule a = x:any b => x rule b = any => x }')
    refute_empty codes('grammar G { pub rule a = any else recover(123, "bad", "v") }')
    assert_empty codes('grammar G { pub rule a = any else recover(eof, "bad", "v") }')
    assert_empty codes('grammar G { pub rule a = any else recover(";", "bad", "v") }')
  end

  def test_malformed_generics
    [
      'grammar Option { pub rule a = any }; fn f() { print(Option?) }',
      'grammar List { pub rule a = any }; fn f() { print(List[1]) }',
      'fn Int.g() {}; fn f() { 1.g() }',
      'fn f[List](x: List) { print(x[0]) }',
      'fn Map.x(self) { print(self.keys()) }',
      'struct S[A] { x: A }; fn S.x(self) { print(self.x) }',
      'fn f[Option](x: Option) { print(x?) }',
      'type A = B; type B = A',
      'type A = List[A]',
      'struct List { n: Int }; fn f(x: List) { print(x[0]) }',
      'fn f() { let x = fn(v) => [v].map(v) }'
    ].each { |src| refute_empty codes(src), src }
  end

  def test_function_result_expectation
    assert_empty codes('fn f() { let id = fn(x) => x; print(id(1), id(true)) }')
    refute_empty codes('fn f() { let read = fn(x) { let f = fn() => x; f() + 1 }; print(read("a")) }')
    assert_empty codes('fn f() -> fn(String) -> Int { fn(x) => x.len() }')
    assert_empty codes('fn f() -> Float { abs(-2.0) }')
    assert_empty codes('fn f() -> Int { ["a"].map(fn(s) => s.len()).fold(0, fn(a, i) => a + i) }')
  end
end
