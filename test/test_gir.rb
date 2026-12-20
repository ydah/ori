# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# Precedence blocks, #Label alternatives, @ast, and extends after grammar normalization
class TestGIR < Minitest::Test
  def run_program(text, files = {})
    Dir.mktmpdir do |dir|
      files.each { |name, body| File.write(File.join(dir, name), body) }
      path = File.join(dir, "main.ori")
      result = Ori.check(text, path: path)
      return [nil, result.diagnostics] unless result.success?
      out = StringIO.new
      Ori::Interp.new(out: out, source: result.source).run(result.ast)
      [out.string, result.diagnostics]
    end
  end

  def codes(text) = Ori.check(text).diagnostics.map(&:code)

  def test_precedence_block_builds_left_and_right_associative_trees
    out, = run_program(<<~ORI)
      enum E { Num(Int), Add(E, E), Sub(E, E), Pow(E, E), Neg(E), Fact(E), Eq(E, E) }
      grammar G {
        skip = " "*
        pub rule expr: E = precedence atom {
          nonassoc "==" => Eq
          left "+" => Add, "-" => Sub
          right "^" => Pow
          prefix "-" => Neg
          postfix "!" => Fact
        }
        rule atom: E = d:re"[0-9]+" => Num(d.to_int()) | "(" e:expr ")" => e
      }
      fn main() {
        print(G.expr.parse("1 - 2 - 3"))
        print(G.expr.parse("2 ^ 3 ^ 4"))
        print(G.expr.parse("--1! + 2 == 3"))
        print(match G.expr.parse("1 == 2 == 3") { Ok(_) => true, Err(_) => false })
      }
    ORI
    assert_equal <<~OUT, out
      Ok(Sub(Sub(Num(1), Num(2)), Num(3)))
      Ok(Pow(Num(2), Pow(Num(3), Num(4))))
      Ok(Eq(Add(Neg(Neg(Fact(Num(1)))), Num(2)), Num(3)))
      false
    OUT
  end

  def test_ast_generates_enum_from_labels_and_operators
    out, diags = run_program(<<~ORI)
      @ast
      pub grammar Calc2 {
        skip = re"[ ]*"
        pub rule expr = precedence atom {
          left "+" => Add, "-" => Sub
          prefix "-" => Neg
        }
        rule atom =
          | n:number #Num
          | "(" e:expr ")" => e
        token number: Int = d:re"[0-9]+" => d.to_int()
      }
      fn main() {
        let e: Expr = Calc2.expr.parse("-(1 + 2) - 3").unwrap()
        print(e)
        match e {
          Sub(lhs: Neg(operand: _), rhs: Num(n)) => print(n)
          _ => print("no")
        }
      }
    ORI
    assert_empty diags.select { _1.severity == :error }, diags.map(&:render).join
    assert_equal "Sub(Neg(Add(Num(1), Num(2))), Num(3))\n3\n", out
  end

  def test_ast_groups_rules_that_pass_values_through
    out, diags = run_program(<<~ORI)
      @ast
      grammar Mini {
        skip = re"[ ]*"
        pub rule block = "{" stmts:stmt* "}" #Block
        rule stmt = let_stmt | expr_stmt
        rule let_stmt = "let" name:ident "=" value:term ";" #Let
        rule expr_stmt = e:term ";" #ExprStmt
        rule term = n:re"[0-9]+" #Lit | v:ident #Var
        token ident: String = re"[a-z]+"
      }
      fn main() {
        let b: Block = Mini.block.parse("{ let x = 1; x; }").unwrap()
        print(b)
      }
    ORI
    assert_empty diags.select { _1.severity == :error }, diags.map(&:render).join
    assert_equal %(Block([Let("x", Lit("1")), ExprStmt(Var("x"))])\n), out
  end

  def test_extends_with_override_and_super
    parent = <<~ORI
      pub enum V { Num(Int), Word(String) }
      pub grammar Base {
        skip = " "*
        pub rule item: V = v:value eof => v
        rule value: V = d:re"[0-9]+" => Num(d.to_int())
      }
    ORI
    out, diags = run_program(<<~ORI, "base.ori" => parent)
      import base.{Base, V, Word}
      grammar Child extends Base {
        override rule value: V = w:re"[a-z]+" => Word(w) | super
      }
      fn main() {
        print(Child.item.parse("abc"))
        print(Child.item.parse("42"))
        print(match Base.item.parse("abc") { Ok(_) => true, Err(_) => false })
      }
    ORI
    assert_empty diags.select { _1.severity == :error }, diags.map(&:render).join
    assert_equal %(Ok(Word("abc"))\nOk(Num(42))\nfalse\n), out
  end

  def test_extends_diagnostics
    text = <<~ORI
      grammar Base { pub rule a = "a" rule b = "b" }
      grammar Child extends Base {
        rule b = "c"
        override rule c = "d"
      }
      grammar Orphan extends Missing { pub rule a = "a" }
    ORI
    assert_equal %w[E0406 E0407 E0410], (codes(text) & %w[E0406 E0407 E0410]).sort
  end

  def test_alternative_order_lints
    assert_includes codes('grammar G { pub rule s = "if" x | "if" x "else" x  token x = "x" }'), "W0402"
    assert_includes codes('grammar G { pub rule s = "a" "b" | "c" | "a" "b" }'), "W0403"
    assert_includes codes('grammar G { pub rule s = "in" id  token id = re"[a-z]+" }'), "W0406"
    refute_includes codes('grammar G { pub rule s = "in" !"x" id  token id = re"[a-z]+" }'), "W0406"
  end

  def test_word_rule_keeps_keywords_off_identifier_prefixes
    out, diags = run_program(<<~ORI)
      grammar G {
        skip = " "*
        pub rule s: String = "in" x:id => "in " + x | x:id => x
        @word token id: String = re"[a-z]+"
      }
      fn main() {
        print(G.s.parse("in abc"))
        print(G.s.parse("index"))
      }
    ORI
    refute_includes diags.map(&:code), "W0406"
    assert_equal %(Ok("in abc")\nOk("index")\n), out
  end
end
