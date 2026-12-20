# frozen_string_literal: true

require_relative "test_helper"

class TestRewrite < Minitest::Test
  PATH = File.expand_path("fixtures/v1/main.ori", __dir__)
  PRELUDE = <<~ORI
    import precedence.{Calc2, Expr}

    rewrite Simplify for Expr {
      `${a} + 0` => a
      `${a} * 1` => a
      `${_} * 0` => `0`
    }
    // Moves additions to the right; only Innermost reaches a normal form.
    rewrite Assoc for Expr {
      `(${a} + ${b}) + ${c}` => `${a} + (${b} + ${c})`
    }
    rewrite Grow for Expr {
      `${a}` => `${a} + 0`
    }
    rewrite Flip for Expr {
      `${a} + ${b}` => `${b} + ${a}`
    }
    fn parse(s: String) -> Expr {
      match Calc2.expr.parse(s) {
        Ok(e) => e
        Err(err) => panic(err.render())
      }
    }
    fn same(e: Expr) -> Bool {
      match e {
        Calc2.expr`${x} * ${x}` => true
        _ => false
      }
    }
  ORI

  def run_main(body, limit: nil)
    r = Ori.check("#{PRELUDE}fn main() {\n#{body}\n}", path: PATH)
    assert r.success?, r.diagnostics.map(&:render).join
    out = StringIO.new
    interp = Ori::Interp.new(out: out, source: r.source)
    interp.instance_variable_set(:@rewrite_limit, limit) if limit
    interp.run(r.ast)
    out.string
  end

  def test_strategies
    assert_equal <<~OUT, run_main(<<~ORI)
      Num(1)
      Add(Num(1), Mul(Num(2), Num(1)))
      Add(Num(1), Add(Num(2), Add(Num(3), Num(4))))
      Add(Add(Num(1), Num(2)), Add(Num(3), Num(4)))
      Add(Add(Num(1), Num(2)), Add(Num(3), Num(4)))
    OUT
      print(Simplify.apply(parse("(1 + 0) * 1 + 0"), strategy: Strategy.BottomUp))
      print(Simplify.apply(parse("1 + 2 * 1 * 1"), strategy: Strategy.Once))
      print(Assoc.apply(parse("((1 + 2) + 3) + 4"), strategy: Strategy.Innermost))
      print(Assoc.apply(parse("((1 + 2) + 3) + 4"), strategy: Strategy.Once))
      print(Assoc.apply(parse("((1 + 2) + 3) + 4"), strategy: Strategy.TopDown))
    ORI
  end

  def test_quotes_build_and_match_trees
    assert_equal "Mul(Neg(Num(2)), Add(Num(1), Num(3)))\ntrue false\n", run_main(<<~ORI)
      let x = Calc2.expr`1 + 3`
      print(Calc2.expr`-2 * (${x})`)
      print(same(parse("(1 + 2) * (1 + 2)")), same(parse("1 * 2")))
    ORI
  end

  def test_runaway_rewrites_stop
    error = assert_raises(Ori::Interp::RuntimeError) do
      run_main("print(Flip.apply(parse(\"1 + 2\"), strategy: Strategy.Innermost))", limit: 1000)
    end
    assert_equal "the rewrite applied its rules more than 1000 times", error.message
    error = assert_raises(Ori::Interp::RuntimeError) { run_main("print(Grow.apply(parse(\"1\"), strategy: Strategy.TopDown))") }
    assert_equal "the rewrite nested too deeply; its rules may build ever larger trees", error.message
  end

  def test_errors
    errors = lambda do |text|
      Ori.check(PRELUDE + text, path: PATH).diagnostics.map { "#{_1.code} #{_1.message}" }
    end
    assert_equal ["E0301 a quote outside `rewrite` names its rule, as in Grammar.rule`...`"], errors.("fn f() -> Expr { `1` }")
    assert_equal ["E0201 grammar Calc2 has no rule `nope`"], errors.("fn f() -> Expr { Calc2.nope`1` }")
    assert_equal ["W0310 the quote names `x`, which is also a variable here; write ${x} to use the variable"],
                 errors.("fn f(x: Expr) -> Expr { Calc2.expr`x + 1` }")
    assert_match(/\AE0301 expected \S*Expr, got Int\z/, errors.("rewrite R for Expr { `${a}` => 1 }").join("|"))
    error = assert_raises(Ori::Interp::RuntimeError) { run_main("print(Calc2.expr`1 +`)") }
    assert_match(/\Athe quote does not parse as rule `expr`: expected/, error.message)
  end
end
